/*
 * MVKSwapchain.mm
 *
 * Copyright (c) 2015-2026 The Brenwill Workshop Ltd. (http://www.brenwill.com)
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 * 
 *     http://www.apache.org/licenses/LICENSE-2.0
 * 
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "MVKSurface.h"
#include "MVKSwapchain.h"
#include "MVKImage.h"
#include "MVKQueue.h"
#include "MVKFoundation.h"
#include "MVKOSExtensions.h"
#include "MVKWatermark.h"
#include "MVKWatermarkTextureContent.h"
#include "MVKWatermarkShaderSource.h"
#include "mvk_datatypes.hpp"
#include <libkern/OSByteOrder.h>
#import <objc/runtime.h>
#import <QuartzCore/CATransaction.h>
#include <dispatch/dispatch.h>
#include <condition_variable>
#include <deque>
#include <chrono>
#include <algorithm>
#include <utility>

#import "CAMetalLayer+MoltenVK.h"
#import "MVKBlockObserver.h"


using namespace std;


#pragma mark -
#pragma mark MVKSwapchainPresenter

// Associate the serial executor with the layer so even a newly created
// surface on the same layer observes a pending handoff. The layer owns
// the executor. An idle direct successor can restore the timeout inline.
@interface MVKPresentationQueue : NSObject {
@public
	dispatch_queue_t queue;
	dispatch_group_t work;
	BOOL timeoutOverridden;
	BOOL previousTimeout;
}
@end

@implementation MVKPresentationQueue
- (instancetype)init {
	if ((self = [super init])) {
		auto attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
		attr = dispatch_queue_attr_make_with_autorelease_frequency(attr, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
		queue = dispatch_queue_create("MoltenVK presentation", attr);
		work = dispatch_group_create();
	}
	return self;
}

- (void)dealloc {
	dispatch_release(work);
	dispatch_release(queue);
	[super dealloc];
}
@end

static MVKPresentationQueue* getPresentationQueue(CAMetalLayer* layer, bool create) {
	static char key;
	if (!layer) { return nil; }
	static mutex queueLock;
	lock_guard<mutex> lock(queueLock);
	auto* executor = (MVKPresentationQueue*)objc_getAssociatedObject(layer, &key);
	if (!executor && create) {
		executor = [MVKPresentationQueue new];
		objc_setAssociatedObject(layer, &key, executor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		[executor release];
	}
	return executor;
}

// The serial queue has no run loop to flush implicit Core Animation transactions.
static void dispatchLayerUpdate(MVKPresentationQueue* executor, dispatch_block_t update,
								shared_ptr<atomic<bool>> configured = nullptr) {
	dispatch_group_async(executor->work, executor->queue, ^{
		[CATransaction begin];
		[CATransaction setDisableActions: YES];
		update();
		[CATransaction commit];
		[CATransaction flush];
		if (configured) { configured->store(true); }
	});
}

static void restoreDrawableTimeout(MVKPresentationQueue* executor, CAMetalLayer* layer) {
	if (executor->timeoutOverridden && [layer respondsToSelector: @selector(setAllowsNextDrawableTimeout:)]) {
		layer.allowsNextDrawableTimeout = executor->previousTimeout;
		executor->timeoutOverridden = NO;
	}
}

// The last reference may belong to either Metal completion handler.
// Release the retained Metal objects away from Metal's callbacks.
class MVKSwapchainPresenter : public enable_shared_from_this<MVKSwapchainPresenter> {
public:
	MVKSwapchainPresenter(MVKSwapchain* swapchain) : _swapchain(swapchain) {}
	~MVKSwapchainPresenter();

	static void dispose(MVKSwapchainPresenter* presenter) {
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			@autoreleasepool { delete presenter; }
		});
	}

	VkResult start();
	void notifyDeviceLost();
	void stop();
	void detach();
	VkResult acquire(uint64_t timeout, MVKSemaphore* semaphore, MVKFence* fence, uint32_t* pIndex);
	void recycle(MVKPresentableSwapchainImage* image);
	VkResult submit(id<MTLCommandBuffer> mtlCmdBuff, MVKImagePresentInfo info);

private:
	struct Present {
		MVKImagePresentInfo info;
		uint64_t serial;
		bool retired = false;
	};

	void publish(Present* frame, bool completed);
	void retire(Present* frame);
	void scheduleLocked();
	void run();
	bool present(Present* frame, id<MTLTexture> src, id<CAMetalDrawable> drawable);
	void trackDisplay(MVKImagePresentInfo info, id<CAMetalDrawable> drawable);

	MVKSwapchain* _swapchain;
	CAMetalLayer* _layer = nil;
	id<MTLCommandQueue> _queue = nil;
	id<MTLRenderPipelineState> _pipeline = nil;
	Present* _inFlight = nullptr;
	id<MTLTexture> _retiredTexture = nil;
	MVKPresentationQueue* _executor = nil;
	bool _scheduled = false;
	mutex _lock;
	condition_variable _changed;
	bool _stopping = false;
	bool _deviceLost = false;
	// Push at the back and pop only retired fronts, keeping pending pointers stable.
	deque<Present> _orderedPresents;
	Present* _ready = nullptr;
	uint64_t _lastCompleted = 0;
	uint64_t _submitted = 0;
};

VkResult MVKSwapchainPresenter::start() {
	@autoreleasepool {
		_layer = [_swapchain->getCAMetalLayer() retain];
		if (!_layer) { return VK_ERROR_SURFACE_LOST_KHR; }
		if (!_swapchain->getImageCount()) { return VK_ERROR_INITIALIZATION_FAILED; }
		_executor = _swapchain->_presentationQueue;	// Owned by the retained layer.
		auto* device = _swapchain->getDevice();
		auto format = _swapchain->getPresentableImage(0)->getMTLPixelFormat();
		VkResult result = device->getPresentationResources(format, _queue, _pipeline);
		if (result != VK_SUCCESS) { return result; }
		lock_guard<mutex> lock(device->_presentationLock);
		device->_presenters.push_back(this);
		return device->getConfigurationResult();
	}
}

// Registration lasts until detach. Never take the device lock while holding _lock.
void MVKDevice::notifyPresentersOfDeviceLoss() {
	lock_guard<mutex> lock(_presentationLock);
	for (auto* presenter : _presenters) { presenter->notifyDeviceLost(); }
}

void MVKSwapchainPresenter::notifyDeviceLost() {
	lock_guard<mutex> lock(_lock);
	_deviceLost = true;
	_changed.notify_all();
}

// Close admission before enqueueing the next owner's configuration. Any
// already admitted step runs to completion ahead of it on the same queue.
void MVKSwapchainPresenter::stop() {
	Present* pending;
	{
		lock_guard<mutex> lock(_lock);
		if (_stopping) { return; }
		_stopping = true;
		pending = std::exchange(_ready, nullptr);
	}
	_changed.notify_all();
	if (pending) { retire(pending); }
}

void MVKSwapchainPresenter::detach() {
	stop();
	auto* device = _swapchain->getDevice();
	{
		lock_guard<mutex> lock(device->_presentationLock);
		mvkRemoveFirstOccurance(device->_presenters, this);
	}
	{
		lock_guard<mutex> lock(_lock);
		// The worker may still be encoding. Keep the source alive until it finishes.
		if (_inFlight) {
			_retiredTexture = std::exchange(_inFlight->info.presentableImage->_mtlTexturePrivate, nil);
		}
		_swapchain = nullptr;
	}
	// The copy binds the texture directly. Drop device tracking outside the callback lock.
	if (_retiredTexture) {
		device->removeResidency(_retiredTexture);
		device->getLiveResources().remove(_retiredTexture);
	}
}

MVKSwapchainPresenter::~MVKSwapchainPresenter() {
	[_retiredTexture release];
	[_pipeline release];
	[_queue release];
	[_layer release];
}

// The render queue cannot encode a deferred acquisition signal before the
// independent presentation queue has finished reading a private texture.
// Only reserve genuinely free images. Signal outside the presenter lock.
VkResult MVKSwapchainPresenter::acquire(uint64_t timeout, MVKSemaphore* semaphore,
									   MVKFence* fence, uint32_t* pIndex) {
	MVKPresentableSwapchainImage* image = nullptr;
	{
		unique_lock<mutex> lock(_lock);
		auto available = [&] {
			if (_stopping || _deviceLost) { return true; }
			for (auto* img : _swapchain->_presentableImages) {
				if (img->_availability.isAvailable &&
					(!image || img->_availability < image->_availability)) { image = img; }
			}
			return image != nullptr;
		};
		if (timeout == UINT64_MAX) {
			_changed.wait(lock, available);
		} else {
			auto duration = chrono::nanoseconds(min<uint64_t>(timeout, INT64_MAX / 2));
			if ( !_changed.wait_for(lock, duration, available) ) { return timeout ? VK_TIMEOUT : VK_NOT_READY; }
		}
		if (_deviceLost) { return VK_ERROR_DEVICE_LOST; }
		if (_stopping) { return VK_ERROR_OUT_OF_DATE_KHR; }
		image->_availability = { _swapchain->getNextAcquisitionID(), false };
	}
	// Allocation may block. Revalidate before reserving a semaphore value,
	// and return this same status after signaling, even on a concurrent resize.
	VkResult status;
	@autoreleasepool {
		id<MTLCommandBuffer> cb = nil;
		bool needsBuffer = semaphore && semaphore->isUsingCommandEncoding();
		if (needsBuffer) {
			cb = image->getDevice()->getAnyQueue()->getMTLCommandBuffer(kMVKCommandUseAcquireNextImage, true);
		}
		{
			lock_guard<mutex> lock(_lock);
			if (_deviceLost) { status = VK_ERROR_DEVICE_LOST; }
			else if (_stopping) { status = VK_ERROR_OUT_OF_DATE_KHR; }
			else {
				status = _swapchain->getSurfaceStatus();
				VkResult deviceStatus = _swapchain->getDevice()->getConfigurationResult();
				if (deviceStatus < 0) { status = deviceStatus; }
			}
		}
		if (status < 0 || (needsBuffer && !cb)) {
			recycle(image);
			return status < 0 ? status : VK_ERROR_OUT_OF_DEVICE_MEMORY;
		}
		if (semaphore) {
			uint64_t token = semaphore->deferSignal();
			semaphore->encodeDeferredSignal(cb, token);
		}
		[cb commit];
	}
	*pIndex = image->_swapchainIndex;
	if (fence) { fence->signal(); }
	return status;
}

void MVKSwapchainPresenter::recycle(MVKPresentableSwapchainImage* image) {
	{
		lock_guard<mutex> lock(_lock);
		image->_availability.isAvailable = true;
	}
	_changed.notify_all();
}

void MVKSwapchainPresenter::retire(Present* frame) {
	auto* image = frame->info.presentableImage;
	{
		lock_guard<mutex> lock(_lock);
		if (_inFlight == frame) {
			_inFlight = nullptr;
			scheduleLocked();
		}
		// A superseded frame can release its slot while an earlier copy runs.
		// Only the contiguous retired prefix may signal fences and present IDs.
		image->_availability.isAvailable = true;
		frame->info.presentableImage = nullptr;
		frame->retired = true;
		while (!_orderedPresents.empty() && _orderedPresents.front().retired) {
			auto& info = _orderedPresents.front().info;
			if (info.fence) {
				info.fence->signal();
				info.fence->release();
			}
			if (_swapchain) { _swapchain->notifyPresentComplete(info); }
			_orderedPresents.pop_front();
		}
	}
	_changed.notify_all();
	image->release();
}

// MVKQueuePresentSurfaceSubmission has already encoded all semaphore waits.
VkResult MVKSwapchainPresenter::submit(id<MTLCommandBuffer> mtlCmdBuff, MVKImagePresentInfo info) {
	if (!mtlCmdBuff) { return VK_ERROR_OUT_OF_DEVICE_MEMORY; }
	Present* frame;
	{
		lock_guard<mutex> lock(_lock);
		_orderedPresents.push_back({ info, ++_submitted });
		frame = &_orderedPresents.back();
		info.presentableImage->retain();
		if (info.fence) { info.fence->retain(); }
	}
	auto presenter = shared_from_this();
	[mtlCmdBuff addCompletedHandler: ^(id<MTLCommandBuffer> cb) {
		presenter->publish(frame, cb.status == MTLCommandBufferStatusCompleted);
	}];
	return VK_SUCCESS;
}

void MVKSwapchainPresenter::publish(Present* frame, bool completed) {
	// A late completion on another queue must not replace a newer frame,
	// even if the worker has already claimed that newer frame.
	{
		lock_guard<mutex> lock(_lock);
		if (completed && !_stopping && !_deviceLost && frame->serial > _lastCompleted) {
			_lastCompleted = frame->serial;
			std::swap(_ready, frame);
			scheduleLocked();
		}
	}
	if (frame) { retire(frame); }
}

// At most one step pending or copying. Never park the serial queue waiting
// for work, a GPU callback, or an acquire. Enqueue under the admission lock.
void MVKSwapchainPresenter::scheduleLocked() {
	if (_scheduled || _inFlight || _stopping || !_ready) { return; }
	_scheduled = true;
	auto presenter = shared_from_this();
	dispatch_group_async(_executor->work, _executor->queue, ^{
		presenter->run();
	});
}

void MVKSwapchainPresenter::run() {
	{
		lock_guard<mutex> lock(_lock);
		if (_stopping) { return; }
	}

	// Leave _ready replaceable throughout the drawable wait.
	id<CAMetalDrawable> drawable = [_layer nextDrawable];
	Present* frame;
	id<MTLTexture> src = nil;
	{
		lock_guard<mutex> lock(_lock);
		if (_stopping) { return; }
		_scheduled = false;
		frame = std::exchange(_ready, nullptr);
		_inFlight = frame;
		src = frame->info.presentableImage->_mtlTexturePrivate;
	}
	if ( !drawable || !src || !present(frame, src, drawable) ) { retire(frame); }
}

bool MVKSwapchainPresenter::present(Present* frame, id<MTLTexture> src, id<CAMetalDrawable> drawable) {
	id<MTLTexture> dst = drawable.texture;
	if ( !dst || src.pixelFormat != dst.pixelFormat ) { return false; }
	{
		lock_guard<mutex> lock(_lock);
		if (_stopping || _deviceLost) { return false; }
	}

	id<MTLCommandBuffer> cb = [_queue commandBuffer];
	if (!cb) { return false; }
	cb.label = @"MoltenVK present swapchain image";
	MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
	pass.colorAttachments[0].texture = dst;
	pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
	pass.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor: pass];
	if ( !enc ) { return false; }
	enc.label = @"MoltenVK copy swapchain image to drawable";
	[enc setRenderPipelineState: _pipeline];
	[enc setFragmentTexture: src atIndex: 0];
	[enc drawPrimitives: MTLPrimitiveTypeTriangle vertexStart: 0 vertexCount: 3];
	[enc endEncoding];

	// A stop before admission discards the drawable. After admission the
	// serial queue orders presentDrawable and commit before reconfiguration.
	// Do not hold the mutex or use the swapchain across either Metal call.
	auto info = frame->info;
	{
		lock_guard<mutex> lock(_lock);
		if (_stopping || _deviceLost || _swapchain->getCAMetalLayer() != _layer) { return false; }
		// Reserve ordering ahead of the device teardown marker before allowing detach.
		[cb enqueue];
#if !MVK_OS_SIMULATOR
		_swapchain->beginPresentation(info);
#endif
	}
	trackDisplay(info, drawable);
	auto presenter = shared_from_this();
	[cb addCompletedHandler: ^(id<MTLCommandBuffer> completed) {
		presenter->retire(frame);
	}];
	if (info.desiredPresentTime) {
		[cb presentDrawable: drawable atTime: (double)info.desiredPresentTime * 1.0e-9];
	} else {
		[cb presentDrawable: drawable];
	}
	[cb commit];
	return true;
}

void MVKSwapchainPresenter::trackDisplay(MVKImagePresentInfo info, id<CAMetalDrawable> drawable) {
#if !MVK_OS_SIMULATOR
	// Display callbacks may lag image reuse. Keep the start time local to
	// this drawable and release the image even if Metal discards the block.
	uint64_t beginTime = mvkGetRuntimeNanoseconds();
	info.presentableImage->retain();
	shared_ptr<MVKPresentableSwapchainImage> image(info.presentableImage,
												 [](MVKPresentableSwapchainImage* img) { img->release(); });
	[drawable addPresentedHandler: ^(id<MTLDrawable> drwbl) {
		lock_guard<mutex> lock(image->_detachmentLock);
		if (image->_swapchain) {
			double t = drwbl.presentedTime;
			uint64_t ns = (t > 0.0) ? (uint64_t)(t * 1.0e9) : 0;
			image->_swapchain->endPresentation(info, beginTime, ns);
		}
	}];
#endif
}


// Direct presentation still acquires lazily. If switching back while
// the previous presenter is busy, include handoff in the drawable attempt.
// Keep this bounded even if Core Animation is waiting for the main loop.
// The caller already handles nil drawables and limits retries.
id<CAMetalDrawable> MVKSwapchain::getDirectDrawable() {
	if (_layerConfigured && !_layerConfigured->load()) {
		auto deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC);
		if (dispatch_group_wait(_presentationQueue->work, deadline)) { return nil; }
	}
	return getCAMetalLayer().nextDrawable;
}

VkResult MVKSwapchain::queuePresentation(id<MTLCommandBuffer> mtlCmdBuff, MVKImagePresentInfo presentInfo) {
	if (mtlCmdBuff) { renderWatermark(presentInfo.presentableImage->getMTLTexture(0), mtlCmdBuff); }
	return _presenter->submit(mtlCmdBuff, presentInfo);
}


#pragma mark -
#pragma mark MVKSwapchain

void MVKSwapchain::propagateDebugName() {
	if (_debugName) {
		size_t imgCnt = _presentableImages.size();
		for (size_t imgIdx = 0; imgIdx < imgCnt; imgIdx++) {
			_presentableImages[imgIdx]->setDebugName([NSString stringWithFormat: @"%@(%lu)", _debugName, imgIdx].UTF8String);
		}
	}
}

CAMetalLayer* MVKSwapchain::getCAMetalLayer() { return _surface->getCAMetalLayer(); }

bool MVKSwapchain::isHeadless() { return _surface->isHeadless(); }

VkResult MVKSwapchain::getImages(uint32_t* pCount, VkImage* pSwapchainImages) {

	// Get the number of surface images
	uint32_t imgCnt = getImageCount();

	// If images aren't actually being requested yet, simply update the returned count
	if ( !pSwapchainImages ) {
		*pCount = imgCnt;
		return VK_SUCCESS;
	}

	// Determine how many images we'll return, and return that number
	VkResult result = (*pCount >= imgCnt) ? VK_SUCCESS : VK_INCOMPLETE;
	*pCount = min(*pCount, imgCnt);

	// Now populate the images
	for (uint32_t imgIdx = 0; imgIdx < *pCount; imgIdx++) {
		pSwapchainImages[imgIdx] = (VkImage)_presentableImages[imgIdx];
	}

	return result;
}

VkResult MVKSwapchain::acquireNextImage(uint64_t timeout,
										VkSemaphore semaphore,
										VkFence fence,
										uint32_t deviceMask,
										uint32_t* pImageIndex) {

	if ( _device->getConfigurationResult() != VK_SUCCESS ) { return _device->getConfigurationResult(); }
	if ( getIsSurfaceLost() ) { return VK_ERROR_SURFACE_LOST_KHR; }

	if (_presenter) {
		return _presenter->acquire(timeout, (MVKSemaphore*)semaphore, (MVKFence*)fence, pImageIndex);
	}

	// Find the image that has the shortest wait by finding the smallest availability measure.
	MVKPresentableSwapchainImage* minWaitImage = nullptr;
	MVKSwapchainImageAvailability minAvailability = { kMVKUndefinedLargeUInt64, false };
	uint32_t imgCnt = getImageCount();
	for (uint32_t imgIdx = 0; imgIdx < imgCnt; imgIdx++) {
		auto* img = getPresentableImage(imgIdx);
		auto imgAvail = img->getAvailability();
		if (imgAvail < minAvailability) {
			minAvailability = imgAvail;
			minWaitImage = img;
		}
	}

	// Return the index of the image with the shortest wait,
	// and signal the semaphore and fence when it's available
	*pImageIndex = minWaitImage->_swapchainIndex;
	VkResult rslt = minWaitImage->acquireAndSignalWhenAvailable((MVKSemaphore*)semaphore, (MVKFence*)fence);
	return rslt ? rslt : getSurfaceStatus();
}

VkResult MVKSwapchain::releaseImages(const VkReleaseSwapchainImagesInfoKHR* pReleaseInfo) {
	for (uint32_t imgIdxIdx = 0; imgIdxIdx < pReleaseInfo->imageIndexCount; imgIdxIdx++) {
		auto* image = getPresentableImage(pReleaseInfo->pImageIndices[imgIdxIdx]);
		if (_presenter) { _presenter->recycle(image); }
		else { image->makeAvailable(); }
	}

	return _surface->getConfigurationResult();
}

uint64_t MVKSwapchain::getNextAcquisitionID() { return ++_currentAcquisitionID; }

bool MVKSwapchain::getIsSurfaceLost() {
	VkResult surfRslt = _surface->getConfigurationResult();
	setConfigurationResult(surfRslt);
	return surfRslt != VK_SUCCESS;
}

VkResult MVKSwapchain::getSurfaceStatus() {
	if (_device->getConfigurationResult() != VK_SUCCESS) { return _device->getConfigurationResult(); }
	if (getIsSurfaceLost()) { return VK_ERROR_SURFACE_LOST_KHR; }
	if ( !hasOptimalSurface() ) { return VK_SUBOPTIMAL_KHR; }
	return VK_SUCCESS;
}

// This swapchain is optimally sized for the surface if the app has specified deliberate
// swapchain scaling, or if the surface is headless, or if the surface extent has not changed 
// since the swapchain was created, and the surface will not need to be scaled when composited.
bool MVKSwapchain::hasOptimalSurface() {
	if (_isDeliberatelyScaled || isHeadless()) { return true; }
	// The previous layer size is not evidence of a resize during handoff.
	if (_layerConfigured && !_layerConfigured->load()) { return true; }

	VkExtent2D surfExtent = _surface->getExtent();
	return (mvkVkExtent2DsAreEqual(surfExtent, _imageExtent) &&
			mvkVkExtent2DsAreEqual(surfExtent, _surface->getNaturalExtent()));
}


#pragma mark Rendering

// Renders the watermark image to the surface.
void MVKSwapchain::renderWatermark(id<MTLTexture> mtlTexture, id<MTLCommandBuffer> mtlCmdBuff) {
    if (getMVKConfig().displayWatermark) {
        if ( !_licenseWatermark ) {
            _licenseWatermark = new MVKWatermarkRandom(getMTLDevice(),
                                                       __watermarkTextureContent,
                                                       __watermarkTextureWidth,
                                                       __watermarkTextureHeight,
                                                       __watermarkTextureFormat,
                                                       getPixelFormats()->getBytesPerRow(__watermarkTextureFormat, __watermarkTextureWidth),
                                                       __watermarkShaderSource);
        }
		_licenseWatermark->render(mtlTexture, mtlCmdBuff, 0.02f);
    } else {
        if (_licenseWatermark) {
            _licenseWatermark->destroy();
            _licenseWatermark = nullptr;
        }
    }
}

// Calculates and remembers the time interval between frames.
// Not threadsafe. Ensure this is called from a threadsafe environment.
void MVKSwapchain::markFrameInterval() {
	uint64_t prevFrameTime = _lastFrameTime;
	_lastFrameTime = mvkGetTimestamp();

	if (prevFrameTime == 0) { return; }		// First frame starts at first presentation

	addPerformanceInterval(getPerformanceStats().queue.frameInterval, prevFrameTime, _lastFrameTime, true);

	auto& mvkCfg = getMVKConfig();
	bool shouldLogOnFrames = mvkCfg.performanceTracking && mvkCfg.activityPerformanceLoggingStyle == MVK_CONFIG_ACTIVITY_PERFORMANCE_LOGGING_STYLE_FRAME_COUNT;
	if (shouldLogOnFrames && (mvkCfg.performanceLoggingFrameCount > 0) && (++_currentPerfLogFrameCount >= mvkCfg.performanceLoggingFrameCount)) {
		_currentPerfLogFrameCount = 0;
		MVKLogInfo("Performance statistics reporting every: %d frames, avg FPS: %.2f, elapsed time: %.3f seconds:",
				   mvkCfg.performanceLoggingFrameCount,
				   (1000.0 / getPerformanceStats().queue.frameInterval.average),
				   mvkGetElapsedMilliseconds() / 1000.0);
		if (getMVKConfig().activityPerformanceLoggingStyle == MVK_CONFIG_ACTIVITY_PERFORMANCE_LOGGING_STYLE_FRAME_COUNT) {
			_device->logPerformanceSummary();
		}
	}
}

VkResult MVKSwapchain::getRefreshCycleDuration(VkRefreshCycleDurationGOOGLE *pRefreshCycleDuration) {
	if (_device->getConfigurationResult() != VK_SUCCESS) { return _device->getConfigurationResult(); }

#if MVK_MACOS && !MVK_MACCAT
    auto* screen = getCAMetalLayer().screenMVK;        // Will be nil if headless
	double framesPerSecond = 60;
	if (screen) {
		CGDirectDisplayID displayId = [[[screen deviceDescription] objectForKey:@"NSScreenNumber"] unsignedIntValue];
		CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayId);
		framesPerSecond = CGDisplayModeGetRefreshRate(mode);
		CGDisplayModeRelease(mode);
		if (framesPerSecond == 0 && [screen respondsToSelector: @selector(maximumFramesPerSecond)])
			framesPerSecond = [screen maximumFramesPerSecond];
		// Builtin panels, e.g., on MacBook, report a zero refresh rate.
		if (framesPerSecond == 0)
			framesPerSecond = 60.0;
	}
#elif MVK_VISIONOS
	NSInteger framesPerSecond = 90;		// TODO: See if this can be obtained from OS instead
#else
    auto* screen = getCAMetalLayer().screenMVK;        // Will be nil if headless
	NSInteger framesPerSecond = 60;
	if ([screen respondsToSelector: @selector(maximumFramesPerSecond)]) {
		framesPerSecond = screen.maximumFramesPerSecond;
	}
#endif

	pRefreshCycleDuration->refreshDuration = (uint64_t)1e9 / framesPerSecond;
	return VK_SUCCESS;
}

VkResult MVKSwapchain::getPastPresentationTiming(uint32_t *pCount, VkPastPresentationTimingGOOGLE *pPresentationTimings) {
	if (_device->getConfigurationResult() != VK_SUCCESS) { return _device->getConfigurationResult(); }

	VkResult res = VK_SUCCESS;

	std::lock_guard<std::mutex> lock(_presentHistoryLock);
	if (pPresentationTimings == nullptr) {
		*pCount = _presentHistoryCount;
	} else {
		uint32_t countRemaining = std::min(_presentHistoryCount, *pCount);
		uint32_t outIndex = 0;

		res = (*pCount >= _presentHistoryCount) ? VK_SUCCESS : VK_INCOMPLETE;
		*pCount = countRemaining;

		while (countRemaining > 0) {
			pPresentationTimings[outIndex] = _presentTimingHistory[_presentHistoryHeadIndex];
			countRemaining--;
			_presentHistoryCount--;
			_presentHistoryHeadIndex = (_presentHistoryHeadIndex + 1) % kMaxPresentationHistory;
			outIndex++;
		}
	}

	return res;
}

VkResult MVKSwapchain::waitForPresent(const VkPresentWait2InfoKHR* pWaitInfo) {
	std::unique_lock lock(_currentPresentIdMutex);
	const auto success = _currentPresentIdCondVar.wait_for(lock, std::chrono::nanoseconds(pWaitInfo->timeout), [this, pWaitInfo] {
		return _currentPresentId >= pWaitInfo->presentId || getConfigurationResult() == VK_ERROR_OUT_OF_DATE_KHR;
	});
	if (getConfigurationResult() == VK_ERROR_OUT_OF_DATE_KHR) return VK_ERROR_OUT_OF_DATE_KHR;
	return success ? VK_SUCCESS : VK_TIMEOUT;
}

void MVKSwapchain::beginPresentation(const MVKImagePresentInfo& presentInfo) {
	_unpresentedImageCount++;
}

void MVKSwapchain::endPresentation(const MVKImagePresentInfo& presentInfo, uint64_t beginPresentTime, uint64_t actualPresentTime) {
	_unpresentedImageCount--;
	if ( !actualPresentTime && isHeadless() ) { actualPresentTime = mvkGetRuntimeNanoseconds(); }
	std::lock_guard<std::mutex> lock(_presentHistoryLock);

	markFrameInterval();
	if ( !actualPresentTime ) { return; }	// A dropped drawable has no display timing sample.
	if (_presentHistoryCount < kMaxPresentationHistory) {
		_presentHistoryCount++;
	} else {
		_presentHistoryHeadIndex = (_presentHistoryHeadIndex + 1) % kMaxPresentationHistory;
	}

	_presentTimingHistory[_presentHistoryIndex].presentID = presentInfo.presentIDGoogle;
	_presentTimingHistory[_presentHistoryIndex].desiredPresentTime = presentInfo.desiredPresentTime;
	_presentTimingHistory[_presentHistoryIndex].actualPresentTime = actualPresentTime;
	// These details are not available in Metal, but can estimate earliestPresentTime by using actualPresentTime instead
	_presentTimingHistory[_presentHistoryIndex].earliestPresentTime = actualPresentTime;
	_presentTimingHistory[_presentHistoryIndex].presentMargin = actualPresentTime > beginPresentTime ? actualPresentTime - beginPresentTime : 0;
	_presentHistoryIndex = (_presentHistoryIndex + 1) % kMaxPresentationHistory;
}

void MVKSwapchain::notifyPresentComplete(const MVKImagePresentInfo& presentInfo) {
	if (presentInfo.presentId != 0) {
		std::unique_lock pidLock(_currentPresentIdMutex);
		_currentPresentId = std::max(_currentPresentId, presentInfo.presentId);
		_currentPresentIdCondVar.notify_all();
	}
}

// Because of a regression in Metal, the most recent one or two presentations may not complete
// and call back. To work around this, if there are any uncompleted presentations, change the
// drawableSize of the CAMetalLayer, which will trigger presentation completion and callbacks.
// The drawableSize will be set to a correct size by the next swapchain created on the same surface.
void MVKSwapchain::forceUnpresentedImageCompletion() {
	if (_unpresentedImageCount) {
		getCAMetalLayer().drawableSize = { 1,1 };
	}
}

void MVKSwapchain::setLayerNeedsDisplay(const VkPresentRegionKHR* pRegion) {
	// The presenter redraws the whole drawable on its serial queue.
	if (_presenter || (_presentationQueue && _surface->_activeSwapchain.load(memory_order_acquire) != this)) { return; }
	auto* mtlLayer = getCAMetalLayer();
	if (_layerConfigured && !_layerConfigured->load()) {
		dispatchLayerUpdate(_presentationQueue, ^{
			[mtlLayer setNeedsDisplay];
		});
		return;
	}
	if (!pRegion || pRegion->rectangleCount == 0) {
		[mtlLayer setNeedsDisplay];
		return;
	}

	for (uint32_t i = 0; i < pRegion->rectangleCount; ++i) {
		CGRect cgRect = mvkCGRectFromVkRectLayerKHR(pRegion->pRectangles[i]);
#if MVK_MACOS
		// VK_KHR_incremental_present specifies an upper-left origin, but macOS by default
		// uses a lower-left origin.
		cgRect.origin.y = mtlLayer.bounds.size.height - cgRect.origin.y;
#endif
		// We were given rectangles in pixels, but -[CALayer setNeedsDisplayInRect:] wants them
		// in points, which is pixels / contentsScale.
		CGFloat scaleFactor = mtlLayer.contentsScale;
		cgRect.origin.x /= scaleFactor;
		cgRect.origin.y /= scaleFactor;
		cgRect.size.width /= scaleFactor;
		cgRect.size.height /= scaleFactor;
		[mtlLayer setNeedsDisplayInRect:cgRect];
	}
}

#if MVK_MACOS
struct CIE1931XY {
	uint16_t x;
	uint16_t y;
} __attribute__((packed));

// According to D.3.28:
//   "[x and y] specify the normalized x and y chromaticity coordinates, respectively...
//    in normalized increments of 0.00002."
static constexpr uint16_t FloatToCIE1931Unorm(float x) { return OSSwapHostToBigInt16((uint16_t)(x * 100000 / 2)); }
static inline CIE1931XY VkXYColorEXTToCIE1931XY(VkXYColorEXT xy) {
	return { FloatToCIE1931Unorm(xy.x), FloatToCIE1931Unorm(xy.y) };
}
#endif

void MVKSwapchain::setHDRMetadataEXT(const VkHdrMetadataEXT& metadata) {
#if MVK_MACOS
	if (_presentationQueue && _surface->_activeSwapchain.load(memory_order_acquire) != this) { return; }
	// We were given metadata as floats, but CA wants it as specified in H.265.
	// More specifically, it wants "Mastering display colour volume" (D.2.28) and
	// "Content light level information" (D.2.35) SEI messages, with big-endian
	// integers. We have to convert.
	struct ColorVolumeSEI {
		CIE1931XY display_primaries[3];  // Green, blue, red
		CIE1931XY white_point;
		uint32_t max_display_mastering_luminance;
		uint32_t min_display_mastering_luminance;
	} __attribute__((packed));
	struct LightLevelSEI {
		uint16_t max_content_light_level;
		uint16_t max_pic_average_light_level;
	} __attribute__((packed));
	ColorVolumeSEI colorVol;
	LightLevelSEI lightLevel;
	// According to D.3.28:
	//   "For describing mastering displays that use red, green, and blue colour
	//    primaries, it is suggested that index value c equal to 0 should correspond
	//    to the green primary, c equal to 1 should correspond to the blue primary
	//    and c equal to 2 should correspond to the red colour primary."
	colorVol.display_primaries[0] = VkXYColorEXTToCIE1931XY(metadata.displayPrimaryGreen);
	colorVol.display_primaries[1] = VkXYColorEXTToCIE1931XY(metadata.displayPrimaryBlue);
	colorVol.display_primaries[2] = VkXYColorEXTToCIE1931XY(metadata.displayPrimaryRed);
	colorVol.white_point = VkXYColorEXTToCIE1931XY(metadata.whitePoint);
	// Later in D.3.28:
	//   "max_display_mastering_luminance and min_display_mastering_luminance specify
	//    the nominal maximum and minimum display luminance, respectively, of the mastering
	//    display in units of 0.0001 candelas [sic] per square metre."
	// N.B. 1 nit = 1 cd/m^2
	colorVol.max_display_mastering_luminance = OSSwapHostToBigInt32((uint32_t)(metadata.maxLuminance * 10000));
	colorVol.min_display_mastering_luminance = OSSwapHostToBigInt32((uint32_t)(metadata.minLuminance * 10000));
	lightLevel.max_content_light_level = OSSwapHostToBigInt16((uint16_t)metadata.maxContentLightLevel);
	lightLevel.max_pic_average_light_level = OSSwapHostToBigInt16((uint16_t)metadata.maxFrameAverageLightLevel);
	NSData* colorVolData = [[NSData alloc] initWithBytes: &colorVol length: sizeof(colorVol)];
	NSData* lightLevelData = [[NSData alloc] initWithBytes: &lightLevel length: sizeof(lightLevel)];
    @autoreleasepool {
        CAEDRMetadata* caMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo: colorVolData
                                                                    contentInfo: lightLevelData
                                                             opticalOutputScale: 1];
        auto* mtlLayer = getCAMetalLayer();
        auto applyMetadata = ^{
            mtlLayer.EDRMetadata = caMetadata;
            mtlLayer.wantsExtendedDynamicRangeContent = YES;
        };
        if (_presenter || (_layerConfigured && !_layerConfigured->load())) {
            dispatchLayerUpdate(_presentationQueue, applyMetadata);
        } else {
            applyMetadata();
        }
    }
	[colorVolData release];
	[lightLevelData release];
#endif
}


#pragma mark Construction

static const char* getPresentModeName(VkPresentModeKHR mode) {
	switch (mode) {
		case VK_PRESENT_MODE_IMMEDIATE_KHR:                 return "IMMEDIATE";
		case VK_PRESENT_MODE_MAILBOX_KHR:                   return "MAILBOX";
		case VK_PRESENT_MODE_FIFO_KHR:                      return "FIFO";
		case VK_PRESENT_MODE_FIFO_RELAXED_KHR:              return "FIFO_RELAXED";
		case VK_PRESENT_MODE_SHARED_DEMAND_REFRESH_KHR:     return "SHARED_DEMAND_REFRESH";
		case VK_PRESENT_MODE_SHARED_CONTINUOUS_REFRESH_KHR: return "SHARED_CONTINUOUS_REFRESH";
		default:                                            return "UNKNOWN";
	}
}

static const char* getSemaphoreStyleName(MVKSemaphoreStyle style) {
	switch (style) {
		case MVKSemaphoreStyleUseMTLEvent:  return "MTLEvent";
		case MVKSemaphoreStyleUseEmulation: return "Emulation";
		case MVKSemaphoreStyleSingleQueue:  return "SingleQueue";
	}
	return "Unknown";
}

MVKSwapchain::MVKSwapchain(MVKDevice* device, const VkSwapchainCreateInfoKHR* pCreateInfo)
	: MVKVulkanAPIDeviceObject(device),
	_surface((MVKSurface*)pCreateInfo->surface),
	_imageExtent(pCreateInfo->imageExtent) {

	setConfigurationResult(_device->getConfigurationResult());
	setConfigurationResult(_surface->getConfigurationResult());
	if (!wasConfigurationSuccessful()) { return; }

	// Claim the surface before changing the previous owner's presentation state.
	auto* oldSwapchain = (MVKSwapchain*)pCreateInfo->oldSwapchain;
	if (!_surface->replaceActiveSwapchain(oldSwapchain, this)) {
		setConfigurationResult(reportError(VK_ERROR_NATIVE_WINDOW_IN_USE_KHR, "vkCreateSwapchainKHR(): pCreateInfo->oldSwapchain does not match the VkSwapchain that is in use by the surface"));
	}
	if (!wasConfigurationSuccessful()) { return; }
	if (oldSwapchain && oldSwapchain->_presenter) { oldSwapchain->_presenter->stop(); }

	memset(_presentTimingHistory, 0, sizeof(_presentTimingHistory));

	// Retrieve the scaling and present mode structs if they are supplied.
	VkSwapchainPresentScalingCreateInfoKHR* pScalingInfo = nullptr;
	VkSwapchainPresentModesCreateInfoKHR* pPresentModesInfo = nullptr;
	for (auto* next = (const VkBaseInStructure*)pCreateInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_SCALING_CREATE_INFO_KHR: {
				pScalingInfo = (VkSwapchainPresentScalingCreateInfoKHR*)next;
				break;
			}
			case VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_MODES_CREATE_INFO_KHR: {
				pPresentModesInfo = (VkSwapchainPresentModesCreateInfoKHR*)next;
				break;
			}
			default:
				break;
		}
	}

	_isDeliberatelyScaled = pScalingInfo && pScalingInfo->scalingBehavior;

	// Set the list of present modes that can be specified in a queue
	// present submission without causing the swapchain to be rebuilt.
	if (pPresentModesInfo) {
		for (uint32_t pmIdx = 0; pmIdx < pPresentModesInfo->presentModeCount; pmIdx++) {
			_compatiblePresentModes.push_back(pPresentModesInfo->pPresentModes[pmIdx]);
		}
	}

	auto& mtlFeats = getMetalFeatures();
	uint32_t imgCnt = mvkClamp(pCreateInfo->minImageCount,
							   mtlFeats.minSwapchainImageCount,
							   mtlFeats.maxSwapchainImageCount);
	// Preserve direct presentation for any swapchain that can switch to FIFO.
	bool decouple = false;
	const char* decoupleReason = nullptr;
	if (getMVKConfig().decoupledPresentation) {
		auto* physDev = getPhysicalDevice();
		bool hasMixedCompatibleModes = false;
		for (auto mode : _compatiblePresentModes) {
			if (mode != pCreateInfo->presentMode) {
				hasMixedCompatibleModes = true;
				break;
			}
		}
		if (!physDev->canUseDecoupledPresentation(_surface)) {
			decoupleReason = physDev->supportsDecoupledPresentation() ? "headless" : "unsupported_platform";
		} else if (pCreateInfo->presentMode != VK_PRESENT_MODE_IMMEDIATE_KHR) {
			decoupleReason = "present_mode";
		} else if (hasMixedCompatibleModes) {
			decoupleReason = "mixed_compatible_modes";
		} else {
			decouple = true;
			decoupleReason = "active";
		}
	}
	if (decouple) {
		_presenter.reset(new MVKSwapchainPresenter(this), MVKSwapchainPresenter::dispose);
		// Reserve room for one copy, one ready image and one producer.
		imgCnt = mtlFeats.maxSwapchainImageCount;
	}
	if (decoupleReason) {
		MVKLogInfo("Swapchain presentation: decoupled=%s, reason=%s, presentMode=%s, compatibleModesCount=%u, semaphoreStyle=%s, imageCount=%u.",
				   decouple ? "enabled" : "disabled",
				   decoupleReason,
				   getPresentModeName(pCreateInfo->presentMode),
				   (uint32_t)_compatiblePresentModes.size(),
				   getSemaphoreStyleName(getPhysicalDevice()->getVkSemaphoreStyle()),
				   imgCnt);
	}
	_presentationQueue = [getPresentationQueue(getCAMetalLayer(), decouple) retain];
	if (decouple && !_presentationQueue) {
		setConfigurationResult(VK_ERROR_SURFACE_LOST_KHR);
		return;
	}
	initCAMetalLayer(pCreateInfo, pScalingInfo, imgCnt);
	if (!wasConfigurationSuccessful()) { return; }
	initSurfaceImages(pCreateInfo, imgCnt);
	if (_presenter && wasConfigurationSuccessful()) {
		setConfigurationResult(_presenter->start());
	}
}

// kCAGravityResize is the Metal default
static CALayerContentsGravity getCALayerContentsGravity(VkSwapchainPresentScalingCreateInfoKHR* pScalingInfo) {

	if( !pScalingInfo ) {                                         return kCAGravityResize; }

	switch (pScalingInfo->scalingBehavior) {
		case VK_PRESENT_SCALING_STRETCH_BIT_KHR:                  return kCAGravityResize;
		case VK_PRESENT_SCALING_ASPECT_RATIO_STRETCH_BIT_KHR:     return kCAGravityResizeAspect;
		case VK_PRESENT_SCALING_ONE_TO_ONE_BIT_KHR:
			switch (pScalingInfo->presentGravityY) {
				case VK_PRESENT_GRAVITY_MIN_BIT_KHR:
					switch (pScalingInfo->presentGravityX) {
						case VK_PRESENT_GRAVITY_MIN_BIT_KHR:      return kCAGravityTopLeft;
						case VK_PRESENT_GRAVITY_CENTERED_BIT_KHR: return kCAGravityTop;
						case VK_PRESENT_GRAVITY_MAX_BIT_KHR:      return kCAGravityTopRight;
						default:                                  return kCAGravityTop;
					}
				case VK_PRESENT_GRAVITY_CENTERED_BIT_KHR:
					switch (pScalingInfo->presentGravityX) {
						case VK_PRESENT_GRAVITY_MIN_BIT_KHR:      return kCAGravityLeft;
						case VK_PRESENT_GRAVITY_CENTERED_BIT_KHR: return kCAGravityCenter;
						case VK_PRESENT_GRAVITY_MAX_BIT_KHR:      return kCAGravityRight;
						default:                                  return kCAGravityCenter;
					}
				case VK_PRESENT_GRAVITY_MAX_BIT_KHR:
					switch (pScalingInfo->presentGravityX) {
						case VK_PRESENT_GRAVITY_MIN_BIT_KHR:      return kCAGravityBottomLeft;
						case VK_PRESENT_GRAVITY_CENTERED_BIT_KHR: return kCAGravityBottom;
						case VK_PRESENT_GRAVITY_MAX_BIT_KHR:      return kCAGravityBottomRight;
						default:                                  return kCAGravityBottom;
					}
				default:                                          return kCAGravityCenter;
			}
		default:                                                  return kCAGravityResize;
	}
}

// Initializes the CAMetalLayer underlying the surface of this swapchain.
void MVKSwapchain::initCAMetalLayer(const VkSwapchainCreateInfoKHR* pCreateInfo,
									VkSwapchainPresentScalingCreateInfoKHR* pScalingInfo,
									uint32_t imgCnt) {

	auto* mtlLayer = getCAMetalLayer();
	if ( !mtlLayer || getIsSurfaceLost() ) { return; }

	// Resolve caller-owned data and validate the color space synchronously.
	// No Vulkan object or pointer into the pNext chain escapes creation.
	CFStringRef colorSpace = nullptr;
	BOOL extendedRange = NO;
	switch (pCreateInfo->imageColorSpace) {
		case VK_COLOR_SPACE_SRGB_NONLINEAR_KHR:
			colorSpace = kCGColorSpaceSRGB;
			break;
		case VK_COLOR_SPACE_DISPLAY_P3_NONLINEAR_EXT:
			colorSpace = kCGColorSpaceDisplayP3;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT:
			colorSpace = kCGColorSpaceExtendedLinearSRGB;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_EXTENDED_SRGB_NONLINEAR_EXT:
			colorSpace = kCGColorSpaceExtendedSRGB;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_DISPLAY_P3_LINEAR_EXT:
			colorSpace = kCGColorSpaceExtendedLinearDisplayP3;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_DCI_P3_NONLINEAR_EXT:
			colorSpace = kCGColorSpaceDCIP3;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_BT709_NONLINEAR_EXT:
			colorSpace = kCGColorSpaceITUR_709;
			break;
		case VK_COLOR_SPACE_BT2020_LINEAR_EXT:
			colorSpace = kCGColorSpaceExtendedLinearITUR_2020;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_HDR10_ST2084_EXT:
			colorSpace = kCGColorSpaceITUR_2100_PQ;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_HDR10_HLG_EXT:
			colorSpace = kCGColorSpaceITUR_2100_HLG;
			extendedRange = YES;
			break;
		case VK_COLOR_SPACE_ADOBERGB_NONLINEAR_EXT:
			colorSpace = kCGColorSpaceAdobeRGB1998;
			break;
		case VK_COLOR_SPACE_PASS_THROUGH_EXT:
			break;
		default:
			setConfigurationResult(reportError(VK_ERROR_FORMAT_NOT_SUPPORTED, "vkCreateSwapchainKHR(): Metal does not support VkColorSpaceKHR value %d.", pCreateInfo->imageColorSpace));
			return;
	}

	auto* oldSwapchain = (MVKSwapchain*)pCreateInfo->oldSwapchain;
	bool forceCompletion = oldSwapchain && oldSwapchain->_unpresentedImageCount.load();
	auto minMagFilter = getMVKConfig().swapchainMinMagFilterUseNearest ? kCAFilterNearest : kCAFilterLinear;
	auto gravity = getCALayerContentsGravity(pScalingInfo);
	auto size = mvkCGSizeFromVkExtent2D(_imageExtent);
	auto device = getMTLDevice();
	auto format = getPixelFormats()->getMTLPixelFormat(pCreateInfo->imageFormat);
	auto alpha = pCreateInfo->compositeAlpha;
	bool sync = pCreateInfo->presentMode != VK_PRESENT_MODE_IMMEDIATE_KHR;
	bool framebufferOnly = !mvkIsAnyFlagEnabled(pCreateInfo->imageUsage, (VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
																		 VK_IMAGE_USAGE_TRANSFER_DST_BIT |
																		 VK_IMAGE_USAGE_SAMPLED_BIT |
																		 VK_IMAGE_USAGE_STORAGE_BIT)) &&
						   !mvkAreAllFlagsEnabled(pCreateInfo->flags, VK_SWAPCHAIN_CREATE_MUTABLE_FORMAT_BIT_KHR);

	auto* executor = _presentationQueue;
	bool decoupled = !!_presenter;
	bool enqueue = decoupled || (executor && dispatch_group_wait(executor->work, DISPATCH_TIME_NOW));
	if (enqueue) { _layerConfigured = make_shared<atomic<bool>>(false); }
	auto configure = ^{
		// Force callbacks for same-size replacement only after the previous
		// presenter has finished its last CPU step.
		if (forceCompletion && CGSizeEqualToSize(size, mtlLayer.drawableSize)) {
			mtlLayer.drawableSize = { 1, 1 };
		}
		if (decoupled && [mtlLayer respondsToSelector: @selector(setAllowsNextDrawableTimeout:)]) {
			if (!executor->timeoutOverridden) {
				executor->previousTimeout = mtlLayer.allowsNextDrawableTimeout;
				executor->timeoutOverridden = YES;
			}
			mtlLayer.allowsNextDrawableTimeout = YES;
		} else if (executor) {
			restoreDrawableTimeout(executor, mtlLayer);
		}
		mtlLayer.drawableSize = size;
		mtlLayer.device = device;
		mtlLayer.pixelFormat = format;
		mtlLayer.maximumDrawableCount = imgCnt;
		mtlLayer.displaySyncEnabledMVK = sync;
		mtlLayer.minificationFilter = minMagFilter;
		mtlLayer.magnificationFilter = minMagFilter;
		mtlLayer.contentsGravity = gravity;
		mtlLayer.framebufferOnly = decoupled || framebufferOnly;
		if (alpha != VK_COMPOSITE_ALPHA_INHERIT_BIT_KHR) {
			mtlLayer.opaque = alpha == VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
		}
		if (colorSpace) { mtlLayer.colorspaceNameMVK = colorSpace; }
		else { mtlLayer.colorspace = nil; }
		mtlLayer.wantsExtendedDynamicRangeContentMVK = extendedRange;
	};
	if (enqueue) { dispatchLayerUpdate(executor, configure, _layerConfigured); }
	else { configure(); }

	// TODO: set additional CAMetalLayer properties before extracting drawables:
	//	- presentsWithTransaction
	//	- drawsAsynchronously
}

// Initializes the array of images used for the surface of this swapchain.
// Private images can be initialized while the layer handoff is pending.
void MVKSwapchain::initSurfaceImages(const VkSwapchainCreateInfoKHR* pCreateInfo, uint32_t imgCnt) {

    if ( _device->getConfigurationResult() != VK_SUCCESS ) { return; }
    if ( getIsSurfaceLost() ) { return; }

	VkImageFormatListCreateInfo fmtListInfo;
	for (const auto* next = (const VkBaseInStructure*)pCreateInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO: {
				fmtListInfo = *(VkImageFormatListCreateInfo*)next;
				fmtListInfo.pNext = VK_NULL_HANDLE;		// Terminate the new chain
				break;
			}
			default:
				break;
		}
	}

    VkExtent2D imgExtent = pCreateInfo->imageExtent;
    VkImageCreateInfo imgInfo = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .pNext = VK_NULL_HANDLE,
		.flags = 0,
        .imageType = VK_IMAGE_TYPE_2D,
        .format = pCreateInfo->imageFormat,
        .extent = mvkVkExtent3DFromVkExtent2D(imgExtent),
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = VK_SAMPLE_COUNT_1_BIT,
        .tiling = VK_IMAGE_TILING_OPTIMAL,
        .usage = pCreateInfo->imageUsage,
    };

	if (mvkAreAllFlagsEnabled(pCreateInfo->flags, VK_SWAPCHAIN_CREATE_MUTABLE_FORMAT_BIT_KHR)) {
		mvkEnableFlags(imgInfo.flags, VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT | VK_IMAGE_CREATE_EXTENDED_USAGE_BIT);
		imgInfo.pNext = &fmtListInfo;
	}
	if (mvkAreAllFlagsEnabled(pCreateInfo->flags, VK_SWAPCHAIN_CREATE_SPLIT_INSTANCE_BIND_REGIONS_BIT_KHR)) {
		// We don't really support this, but set the flag anyway.
		mvkEnableFlags(imgInfo.flags, VK_IMAGE_CREATE_SPLIT_INSTANCE_BIND_REGIONS_BIT);
	}

	// Direct presentation retrieves drawables lazily. Private images are
	// allocated up front even when deferred allocation is permitted.

	for (uint32_t imgIdx = 0; imgIdx < imgCnt; imgIdx++) {
		_presentableImages.push_back(_device->createPresentableSwapchainImage(&imgInfo, this, imgIdx, nullptr));
		if (_presenter) { setConfigurationResult(_presentableImages[imgIdx]->getConfigurationResult()); }
	}

	if (_layerConfigured && !_layerConfigured->load()) {
		MVKLogInfo("Created %d swapchain images with size (%d, %d) during layer handoff.", imgCnt, imgExtent.width, imgExtent.height);
		return;
	}
	auto* mtlLayer = getCAMetalLayer();
	if (mtlLayer) {
		NSString* screenName = @"Main Screen";
#if MVK_MACOS && !MVK_MACCAT
		// To prevent deadlocks, avoid dispatching screenMVK to the main thread at the cost of a less informative log.
		if (NSThread.isMainThread) {
			auto* screen = mtlLayer.screenMVK;
			screenName = screen.localizedName;
		}
#endif
		MVKLogInfo("Created %d swapchain images with size (%d, %d) and contents scale %.1f in layer %s (%p) on screen %s.",
				   imgCnt, imgExtent.width, imgExtent.height, mtlLayer.contentsScale, mtlLayer.name.UTF8String, mtlLayer, screenName.UTF8String);
	} else {
		MVKLogInfo("Created %d swapchain images with size (%d, %d) on headless surface.", imgCnt, imgExtent.width, imgExtent.height);
	}
}

void MVKSwapchain::destroy() {
	if (_presenter) { _presenter->detach(); }
	// If this swapchain was not replaced by a new swapchain, remove this swapchain
	// from the surface, and force any outstanding presentations to complete.
	if (_surface->replaceActiveSwapchain(this, nullptr)) {
		if (_presentationQueue) {
			auto* executor = _presentationQueue;
			auto* layer = getCAMetalLayer();
			bool forceCompletion = _unpresentedImageCount.load() != 0;
			if (layer) {
				dispatchLayerUpdate(executor, ^{
					if (forceCompletion) { layer.drawableSize = { 1, 1 }; }
					restoreDrawableTimeout(executor, layer);
				});
			}
		} else {
			forceUnpresentedImageCompletion();
		}
	}
	for (auto& img : _presentableImages) { _device->destroyPresentableSwapchainImage(img, NULL); }
	MVKVulkanAPIDeviceObject::destroy();
}

MVKSwapchain::~MVKSwapchain() {
	[_presentationQueue release];
    if (_licenseWatermark) { _licenseWatermark->destroy(); }
}

