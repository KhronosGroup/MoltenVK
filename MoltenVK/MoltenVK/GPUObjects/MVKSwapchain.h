/*
 * MVKSwapchain.h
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

#pragma once

#include "MVKDevice.h"
#include "MVKImage.h"
#include "MVKSmallVector.h"
#include <mutex>
#include <deque>

#import <Metal/Metal.h>

class MVKWatermark;


#pragma mark -
#pragma mark MVKSwapchain

/** Represents a Vulkan swapchain. */
class MVKSwapchain : public MVKVulkanAPIDeviceObject {

public:

	/** Returns the Vulkan type of this object. */
	VkObjectType getVkObjectType() override { return VK_OBJECT_TYPE_SWAPCHAIN_KHR; }

	/** Returns the debug report object type of this object. */
	VkDebugReportObjectTypeEXT getVkDebugReportObjectType() override { return VK_DEBUG_REPORT_OBJECT_TYPE_SWAPCHAIN_KHR_EXT; }

	/** Returns the CAMetalLayer underlying the surface used by this swapchain. */
	CAMetalLayer* getCAMetalLayer();

	/** Returns whether the surface is headless. */
	bool isHeadless();

	/** Returns the number of images in this swapchain. */
	uint32_t getImageCount() { return (uint32_t)_presentableImages.size(); }

	/** Returns the size of the images in this swapchain. */
	VkExtent2D getImageExtent() { return _imageExtent; }

	/** Returns the image at the specified index. */
	MVKPresentableSwapchainImage* getPresentableImage(uint32_t index) { return _presentableImages[index]; }

	/**
	 * Returns the array of presentable images associated with this swapchain.
	 *
	 * If pSwapchainImages is null, the value of pCount is updated with the number of
	 * presentable images associated with this swapchain.
	 *
	 * If pSwapchainImages is not null, then pCount images are copied into the array.
	 * If the number of available images is less than pCount, the value of pCount is
	 * updated to indicate the number of images actually returned in the array.
	 *
	 * Returns VK_SUCCESS if successful. Returns VK_INCOMPLETE if the number of supported
	 * images is larger than pCount. Returns other values if an error occurs.
	 */
	VkResult getImages(uint32_t* pCount, VkImage* pSwapchainImages);

	/** Returns the index of the next acquireable image. */
	VkResult acquireNextImage(uint64_t timeout,
							  VkSemaphore semaphore,
							  VkFence fence,
							  uint32_t deviceMask,
							  uint32_t* pImageIndex);

	/** Releases swapchain images. */
	VkResult releaseImages(const VkReleaseSwapchainImagesInfoKHR* pReleaseInfo);

	/** Returns the status of the surface. Surface loss takes precedence over sub-optimal errors. */
	VkResult getSurfaceStatus();

	/** Adds HDR metadata to this swapchain. */
	void setHDRMetadataEXT(const VkHdrMetadataEXT& metadata);
	
	/** VK_GOOGLE_display_timing - returns the duration of the refresh cycle */
	VkResult getRefreshCycleDuration(VkRefreshCycleDurationGOOGLE *pRefreshCycleDuration);
	
	/** VK_GOOGLE_display_timing - returns past presentation times */
	VkResult getPastPresentationTiming(uint32_t *pCount, VkPastPresentationTimingGOOGLE *pPresentationTimings);

	/**
	 * VK_EXT_present_timing - the present stages a swapchain reports times for: when the present's queue operations
	 * have completed, and when the drawable appeared on screen. Other requested stages are reported as zero.
	 */
	static constexpr VkPresentStageFlagsEXT kPresentStagesTimed = (VK_PRESENT_STAGE_QUEUE_OPERATIONS_END_BIT_EXT |
																   VK_PRESENT_STAGE_IMAGE_FIRST_PIXEL_VISIBLE_BIT_EXT);

	/** VK_EXT_present_timing - sets the number of results the swapchain keeps until they are retrieved. */
	VkResult setPresentTimingQueueSize(uint32_t size);

	/** VK_EXT_present_timing - returns the refresh cycle, and the counter that changes when it does. */
	VkResult getTimingProperties(VkSwapchainTimingPropertiesEXT* pProperties, uint64_t* pCounter);

	/** VK_EXT_present_timing - returns the time domains present stage times are reported in. */
	VkResult getTimeDomainProperties(VkSwapchainTimeDomainPropertiesEXT* pProperties, uint64_t* pCounter);

	/** VK_EXT_present_timing - returns, and frees the slots of, the results of past presents. */
	VkResult getPastPresentationTiming(const VkPastPresentationTimingInfoEXT* pInfo,
									   VkPastPresentationTimingPropertiesEXT* pProperties);

	/**
	 * VK_EXT_present_timing - reserves a results slot for a present that asks for present stage times.
	 * Returns zero if the results queue is full, or a token identifying the slot.
	 */
	uint64_t reservePresentTiming(const VkPresentTimingInfoEXT& timingInfo, uint64_t presentId);

	/** VK_EXT_present_timing - records the time of a present stage, or zero if it is not known. */
	void setPresentStageTime(uint64_t token, VkPresentStageFlagsEXT stage, uint64_t timeNS);

	/** Waits for the swapchain present ID to meet or exceed the provided ID. */
	VkResult waitForPresent(const VkPresentWait2InfoKHR* pWaitInfo);

	/** Marks parts of the underlying CAMetalLayer as needing update. */
	void setLayerNeedsDisplay(const VkPresentRegionKHR* pRegion);

	void destroy() override;

#pragma mark Construction
	
	MVKSwapchain(MVKDevice* device, const VkSwapchainCreateInfoKHR* pCreateInfo);

	~MVKSwapchain() override;

protected:
	friend class MVKPresentableSwapchainImage;

	void propagateDebugName() override;
	void initCAMetalLayer(const VkSwapchainCreateInfoKHR* pCreateInfo,
						  VkSwapchainPresentScalingCreateInfoKHR* pScalingInfo,
						  uint32_t imgCnt);
	void initSurfaceImages(const VkSwapchainCreateInfoKHR* pCreateInfo, uint32_t imgCnt);
	bool getIsSurfaceLost();
	bool hasOptimalSurface();
	uint64_t getNextAcquisitionID();
    void renderWatermark(id<MTLTexture> mtlTexture, id<MTLCommandBuffer> mtlCmdBuff);
    void markFrameInterval();
	void beginPresentation(const MVKImagePresentInfo& presentInfo);
	void endPresentation(const MVKImagePresentInfo& presentInfo, uint64_t beginPresentTime, uint64_t actualPresentTime = 0);
	void notifyPresentComplete(const MVKImagePresentInfo& presentInfo);
	void forceUnpresentedImageCompletion();
	double getMinimumDurationPresentTime(uint64_t durationNS);
	void sampleRefreshCycleDuration();
	void notePresentedTime(uint64_t presentedNS);

	MVKSurface* _surface = nullptr;
    MVKWatermark* _licenseWatermark = nullptr;
	MVKSmallVector<MVKPresentableSwapchainImage*, kMVKMaxSwapchainImageCount> _presentableImages;
	MVKSmallVector<VkPresentModeKHR, 2> _compatiblePresentModes;
	static const int kMaxPresentationHistory = 60;
	VkPastPresentationTimingGOOGLE _presentTimingHistory[kMaxPresentationHistory];
	std::atomic<uint64_t> _currentAcquisitionID = 0;
	std::mutex _presentHistoryLock;
	std::mutex _minimumDurationLock;
	uint64_t _lastPresentedNS = 0;		// Host clock time the last drawable shown appeared, under _minimumDurationLock
	uint64_t _lastMinimumDurationTargetNS = 0;
	std::atomic<uint64_t> _refreshCycleNS = 0;		// Zero until measured
	// VK_EXT_present_timing: the presents that asked for stage times and whose results have not been retrieved,
	// in present order, under _presentTimingLock.
	struct PresentTimingRecord {
		uint64_t token;
		uint64_t presentId;
		uint64_t targetTime;
		uint64_t timeDomainId;
		VkPresentStageFlagsEXT stageQueries;
		VkPresentStageFlagsEXT stagesRecorded;
		uint64_t stageTimes[4];		// By present stage bit index
	};
	std::deque<PresentTimingRecord> _presentTimings;
	std::mutex _presentTimingLock;
	uint64_t _lastPresentTimingToken = 0;
	uint64_t _timingPropertiesCounter = 0;
	uint64_t _timingPropertiesRefreshNS = 0;
	uint32_t _presentTimingQueueSize = 0;
	std::mutex _currentPresentIdMutex;
	std::condition_variable _currentPresentIdCondVar;
	uint64_t _currentPresentId = 0;
	uint64_t _lastFrameTime = 0;
	VkExtent2D _imageExtent = {0, 0};
	std::atomic<uint32_t> _unpresentedImageCount = 0;
	uint32_t _currentPerfLogFrameCount = 0;
	uint32_t _presentHistoryCount = 0;
	uint32_t _presentHistoryIndex = 0;
	uint32_t _presentHistoryHeadIndex = 0;
	bool _isDeliberatelyScaled = false;
};
