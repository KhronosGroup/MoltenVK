/*
 * MVKBuffer.mm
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

#include "MVKBuffer.h"
#include "MVKCommandBuffer.h"
#include "MVKFoundation.h"
#include "mvk_datatypes.hpp"

using namespace std;


#pragma mark -
#pragma mark MVKBuffer

void MVKBuffer::propagateDebugName() {
	if (!_debugName) { return; }
	if (_deviceMemory &&
		_deviceMemory->isDedicatedAllocation() &&
		_deviceMemory->_debugName.length == 0) {

		_deviceMemory->setDebugName(_debugName.UTF8String);
	}
	setMetalObjectLabel(_mtlBuffer, _debugName);
}


#pragma mark Resource memory

VkResult MVKBuffer::getMemoryRequirements(VkMemoryRequirements* pMemoryRequirements) {
	if (_isSparse) {
		// Bound in sparse blocks from private (heap-backed) memory.
		VkDeviceSize block = MVKPhysicalDevice::kSparseBlockSize;
		pMemoryRequirements->size = mvkAlignByteCount(getByteCount(), block);
		pMemoryRequirements->alignment = block;
		pMemoryRequirements->memoryTypeBits = getPhysicalDevice()->getPrivateMemoryTypes();
		mvkDisableFlags(pMemoryRequirements->memoryTypeBits, getPhysicalDevice()->getLazilyAllocatedMemoryTypes());
		return VK_SUCCESS;
	}
	if (getMetalFeatures().placementHeaps) {
		MTLSizeAndAlign sizeAndAlign = [getMTLDevice() heapBufferSizeAndAlignWithLength: getByteCount() 
																				options: MTLResourceStorageModePrivate];
		pMemoryRequirements->size = sizeAndAlign.size;
		pMemoryRequirements->alignment = sizeAndAlign.align;
	} else {
		pMemoryRequirements->size = getByteCount();
		pMemoryRequirements->alignment = _byteAlignment;
	}
	pMemoryRequirements->memoryTypeBits = getPhysicalDevice()->getAllMemoryTypes();
	// Memoryless storage is not allowed for buffers
	mvkDisableFlags(pMemoryRequirements->memoryTypeBits, getPhysicalDevice()->getLazilyAllocatedMemoryTypes());
	return VK_SUCCESS;
}

VkResult MVKBuffer::getMemoryRequirements(VkMemoryRequirements2* pMemoryRequirements) {
	pMemoryRequirements->sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2;
	getMemoryRequirements(&pMemoryRequirements->memoryRequirements);
	for (auto* next = (VkBaseOutStructure*)pMemoryRequirements->pNext; next; next = next->pNext) {
		switch (next->sType) {
		case VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS: {
			auto* dedicatedReqs = (VkMemoryDedicatedRequirements*)next;
			dedicatedReqs->requiresDedicatedAllocation = _requiresDedicatedMemoryAllocation;
			dedicatedReqs->prefersDedicatedAllocation = dedicatedReqs->requiresDedicatedAllocation;
			break;
		}
		default:
			break;
		}
	}
	return VK_SUCCESS;
}

VkResult MVKBuffer::bindDeviceMemory(MVKDeviceMemory* mvkMem, VkDeviceSize memOffset) {
	if (_isSparse) { return reportError(VK_ERROR_VALIDATION_FAILED_EXT, "vkBindBufferMemory(): Sparse buffers are bound with vkQueueBindSparse()."); }
	if (_deviceMemory) { MVKDeviceMemory::removeBuffer(&_deviceMemory, this); }
	MVKResource::bindDeviceMemory(mvkMem, memOffset);

	propagateDebugName();

	return _deviceMemory ? _deviceMemory->addBuffer(this) : VK_SUCCESS;
}

VkResult MVKBuffer::bindDeviceMemory2(const VkBindBufferMemoryInfo* pBindInfo) {
	VkResult res = bindDeviceMemory((MVKDeviceMemory*)pBindInfo->memory, pBindInfo->memoryOffset);
	for (const auto* next = (const VkBaseInStructure*)pBindInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_BIND_MEMORY_STATUS: {
				auto* pBindMemoryStatus = (const VkBindMemoryStatus*)next;
				*(pBindMemoryStatus->pResult) = res;
				break;
			}
			default:
				break;
		}
	}
	return res;
}

void MVKBuffer::applyMemoryBarrier(MVKPipelineBarrier& barrier,
                                   MVKCommandEncoder* cmdEncoder,
                                   MVKCommandUse cmdUse) {
#if MVK_MACOS
	if ( needsHostReadSync(barrier) ) {
		[cmdEncoder->getMTLBlitEncoder(cmdUse) synchronizeResource: getMTLBuffer()];
	}
#endif
}

void MVKBuffer::applyBufferMemoryBarrier(MVKPipelineBarrier& barrier,
                                         MVKCommandEncoder* cmdEncoder,
                                         MVKCommandUse cmdUse) {
#if MVK_MACOS
	if ( needsHostReadSync(barrier) ) {
		[cmdEncoder->getMTLBlitEncoder(cmdUse) synchronizeResource: getMTLBuffer()];
	}
#endif
}

// Returns whether the specified buffer memory barrier requires a sync between this
// buffer and host memory for the purpose of the host reading texture memory.
bool MVKBuffer::needsHostReadSync(MVKPipelineBarrier& barrier) {
#if MVK_MACOS
	return (!isUnifiedMemoryGPU() &&
			mvkIsAnyFlagEnabled(barrier.dstStageMask, (VK_PIPELINE_STAGE_HOST_BIT)) &&
			mvkIsAnyFlagEnabled(barrier.dstAccessMask, (VK_ACCESS_HOST_READ_BIT)) &&
			isMemoryHostAccessible() && !isMemoryHostCoherent());
#else
	return false;
#endif
}

bool MVKBuffer::overlaps(VkDeviceSize offset, VkDeviceSize size, VkDeviceSize &overlapOffset, VkDeviceSize &overlapSize) {
    VkDeviceSize end = offset + size;
    VkDeviceSize bufferEnd = _deviceMemoryOffset + _byteCount;
    if (offset < bufferEnd && end > _deviceMemoryOffset) {
        overlapOffset = max(_deviceMemoryOffset, offset);
        overlapSize = min(bufferEnd, end) - overlapOffset;
        return true;
    }

    return false;
}


#pragma mark Metal

id<MTLBuffer> MVKBuffer::getMTLBuffer() {
	if (_mtlBuffer) { return _mtlBuffer; }
	if (_deviceMemory) {
		if (_deviceMemory->getMTLHeap()) {
            lock_guard<mutex> lock(_lock);
            if (_mtlBuffer) { return _mtlBuffer; }
			id<MTLBuffer> buf = [_deviceMemory->getMTLHeap() newBufferWithLength: getByteCount()
			                                                             options: _deviceMemory->getMTLResourceOptions()
			                                                              offset: _deviceMemoryOffset];	// retained
			_device->makeResident(buf);
			_device->getLiveResources().add(buf);
			_mtlBuffer = buf;
			propagateDebugName();
			return _mtlBuffer;
		} else {
			return _deviceMemory->getMTLBuffer();
		}
	}
	return nil;
}

uint64_t MVKBuffer::getMTLBufferGPUAddress() {
	return [getMTLBuffer() gpuAddress] + getMTLBufferOffset();
}

#pragma mark Construction

MVKBuffer::MVKBuffer(MVKDevice* device, const VkBufferCreateInfo* pCreateInfo) : MVKResource(device), _usage(pCreateInfo->usage) {
    _byteAlignment = getMetalFeatures().mtlBufferAlignment;
    _byteCount = pCreateInfo->size;

	for (const auto* next = (VkBaseInStructure*)pCreateInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_BUFFER_USAGE_FLAGS_2_CREATE_INFO:
				_usage |= ((VkBufferUsageFlags2CreateInfo*)next)->usage;
				break;
			default:
				break;
		}
	}

	for (const auto* next = (const VkBaseInStructure*)pCreateInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO: {
				auto* pExtMemInfo = (const VkExternalMemoryBufferCreateInfo*)next;
				initExternalMemory(pExtMemInfo->handleTypes);
				break;
			}
			default:
				break;
		}
	}

	if (mvkIsAnyFlagEnabled(pCreateInfo->flags, VK_BUFFER_CREATE_SPARSE_BINDING_BIT)) { initSparse(); }
}

// A placement sparse MTLBuffer, which vkQueueBindSparse() maps onto memory heaps in 64 KiB blocks.
// Unmapped blocks read zero and drop writes.
void MVKBuffer::initSparse() {
	if ( !getPhysicalDevice()->supportsSparseResources() ) {
		setConfigurationResult(reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCreateBuffer(): Sparse buffers are not supported on this device."));
		return;
	}
	_isSparse = true;
#if MVK_XCODE_26 && MVK_MACOS
	_mtlBuffer = [getMTLDevice() newBufferWithLength: mvkAlignByteCount(getByteCount(), MVKPhysicalDevice::kSparseBlockSize)
											 options: MTLResourceStorageModePrivate
							 placementSparsePageSize: MTLSparsePageSize64];	// retained
#endif
	if ( !_mtlBuffer ) {
		setConfigurationResult(reportError(VK_ERROR_OUT_OF_DEVICE_MEMORY, "vkCreateBuffer(): Could not create a sparse buffer of %llu bytes.", getByteCount()));
		return;
	}
	_device->makeResident(_mtlBuffer);
	_device->getLiveResources().add(_mtlBuffer);
	_sparseBlocks.resize(_mtlBuffer.length / MVKPhysicalDevice::kSparseBlockSize, { nil, 0 });
}

void MVKBuffer::updateSparseBlocks(NSRange blocks, id<MTLHeap> heap, NSUInteger heapOffset,
								   MVKSmallVector<MVKSparseTexelViewMapping, 4>& viewMappings) {
	lock_guard<mutex> lock(_sparseLock);
	NSUInteger end = std::min(NSMaxRange(blocks), (NSUInteger)_sparseBlocks.size());
	for (NSUInteger b = blocks.location; b < end; b++) {
		auto& block = _sparseBlocks[b];
		[heap retain];
		[block.first release];
		block = { heap, heap ? heapOffset + (b - blocks.location) : 0 };
	}
	for (auto& view : _sparseTexelViews) {
		NSUInteger start = std::max(blocks.location, view.firstBlock);
		NSUInteger stop = std::min(end, view.firstBlock + view.blockCount);
		if (start >= stop) { continue; }
		viewMappings.push_back({ [view.texture retain], [heap retain],
								 NSMakeRange(start - view.firstBlock, stop - start), heapOffset + (start - blocks.location) });
	}
}

#if MVK_XCODE_26 && MVK_MACOS
// Maps the textures of texel buffer views made after their sparse buffers were bound, waiting for that. A queue of its
// own, which never waits for anything, so that a view can be made while a bind waits for semaphores (the bind maps
// the textures of the views that exist when it is submitted; the view gets the buffer's mappings as submitted so far).
static void mvkMapSparseTexelView(id<MTLDevice> mtlDevice, id<MTLTexture> texture, id<MTLHeap> const* heaps,
								  const MTL4UpdateSparseTextureMappingOperation* ops, size_t count) {
	static mutex lock;
	static id<MTLDevice> queueDevice = nil;
	static id<MTL4CommandQueue> queue = nil;
	static id<MTLSharedEvent> event = nil;
	static uint64_t value = 0;

	lock_guard<mutex> guard(lock);
	if (queueDevice != mtlDevice) {
		[queue release];
		[event release];
		[queueDevice release];
		queue = [mtlDevice newMTL4CommandQueueWithDescriptor: [[MTL4CommandQueueDescriptor new] autorelease] error: nil];	// retained
		event = [mtlDevice newSharedEvent];		// retained
		queueDevice = [mtlDevice retain];
	}
	if ( !queue || !event ) { return; }
	for (size_t i = 0; i < count; ) {
		size_t n = 1;
		while (i + n < count && heaps[i + n] == heaps[i]) { n++; }
		[queue updateTextureMappings: texture heap: heaps[i] operations: &ops[i] count: n];
		i += n;
	}
	[queue signalEvent: event value: ++value];
	[event waitUntilSignaledValue: value timeoutMS: 10000];
}
#endif

// Metal can't make a texture of a sparse buffer: a texel buffer view of one is a sparse texture buffer of its own,
// mapped onto the memory of the blocks it covers, as they are mapped now and by each later vkQueueBindSparse().
// It must start at a block. A sparse texture buffer's tile is one 64 KiB block of texels, in order, whatever the format.
id<MTLTexture> MVKBuffer::newSparseTexelView(MTLTextureDescriptor* mtlTexDesc, NSUInteger offset, NSUInteger byteCount) {
#if MVK_XCODE_26 && MVK_MACOS
	NSUInteger blockSize = MVKPhysicalDevice::kSparseBlockSize;
	if (offset % blockSize || offset / blockSize >= _sparseBlocks.size()) {
		reportWarning(VK_ERROR_FEATURE_NOT_PRESENT, "vkCreateBufferView(): A texel buffer view of a sparse buffer must start at a multiple of %lu bytes. This view reads zero.", (unsigned long)blockSize);
		return nil;
	}
	mtlTexDesc.placementSparsePageSize = MTLSparsePageSize64;
	id<MTLTexture> texture = [getMTLDevice() newTextureWithDescriptor: mtlTexDesc];	// retained
	if ( !texture ) { return nil; }

	NSUInteger firstBlock = offset / blockSize;
	NSUInteger blockCount = std::min(mvkCeilingDivide(byteCount, blockSize), _sparseBlocks.size() - firstBlock);

	lock_guard<mutex> lock(_sparseLock);
	MVKSmallVector<MTL4UpdateSparseTextureMappingOperation, 8> ops;
	MVKSmallVector<id<MTLHeap>, 8> heaps;
	for (NSUInteger b = 0; b < blockCount; ) {
		const auto& block = _sparseBlocks[firstBlock + b];
		NSUInteger n = 1;
		if (block.first) {
			while (b + n < blockCount && _sparseBlocks[firstBlock + b + n].first == block.first &&
				   _sparseBlocks[firstBlock + b + n].second == block.second + n) { n++; }
			MTL4UpdateSparseTextureMappingOperation op = {};
			op.mode = MTLSparseTextureMappingModeMap;
			op.textureRegion = MTLRegionMake1D(b, n);
			op.heapOffset = block.second;
			ops.push_back(op);
			heaps.push_back(block.first);
		}
		b += n;
	}
	if ( !ops.empty() ) { mvkMapSparseTexelView(getMTLDevice(), texture, heaps.data(), ops.data(), ops.size()); }
	_sparseTexelViews.push_back({ [texture retain], firstBlock, blockCount });
	_sparseTexelViewCount.fetch_add(1);
	return texture;
#else
	return nil;
#endif
}

void MVKBuffer::removeSparseTexelView(id<MTLTexture> texture) {
	lock_guard<mutex> lock(_sparseLock);
	for (size_t i = 0; i < _sparseTexelViews.size(); i++) {
		if (_sparseTexelViews[i].texture == texture) {
			[texture release];
			_sparseTexelViews.erase(_sparseTexelViews.begin() + i);
			_sparseTexelViewCount.fetch_sub(1);
			return;
		}
	}
}


void MVKBuffer::initExternalMemory(VkExternalMemoryHandleTypeFlags handleTypes) {
	if ( !handleTypes ) { return; }

	auto& xmProps = getPhysicalDevice()->getExternalBufferProperties((VkExternalMemoryHandleTypeFlagBits)handleTypes);
	if (xmProps.compatibleHandleTypes == 0) {
		setConfigurationResult(reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCreateBuffer(): Only Metal and host external memory handle types are supported."));
		return;
 	}

	_externalMemoryHandleTypes = handleTypes;
	_requiresDedicatedMemoryAllocation = _requiresDedicatedMemoryAllocation || mvkIsAnyFlagEnabled(xmProps.externalMemoryFeatures, VK_EXTERNAL_MEMORY_FEATURE_DEDICATED_ONLY_BIT);
}

// Memory detached in destructor too, as a fail-safe.
MVKBuffer::~MVKBuffer() {
	detachMemory();
	for (auto& block : _sparseBlocks) { [block.first release]; }
	for (auto& view : _sparseTexelViews) { [view.texture release]; }
}

// Overridden to detach from the resource memory when the app destroys this object.
// This object can be retained in a descriptor after the app destroys it, even
// though the descriptor can't use it. But doing so retains usuable resource memory.
// In addition, a potential race condition exists if the app updates the descriptor
// on one thread at the same time it is destroying the buffer and freeing the device
// memory on another thread. The race condition occurs when the device memory calls
// back to this buffer to unbind from it. By detaching from the device memory here,
// (when the app destroys the buffer), even if this buffer is retained by a descriptor,
// when the device memory is freed by the app, it won't try to call back here to unbind.
void MVKBuffer::destroy() {
	detachMemory();
	MVKResource::destroy();
}

// Potentially called twice, from destroy() and destructor, so ensure everything is nulled out.
void MVKBuffer::detachMemory() {
	if (_deviceMemory) { MVKDeviceMemory::removeBuffer(&_deviceMemory, this); }
	MVKLiveResourceSet& live = _device->getLiveResources();
	if (id<MTLBuffer> buf = _mtlBuffer) {
		_mtlBuffer = nil;
		_device->removeResidency(buf);
		live.remove(buf);
		[buf release];
	}
}


#pragma mark -
#pragma mark MVKBufferView

void MVKBufferView::propagateDebugName() {
	setMetalObjectLabel(_mtlTexture, _debugName);
}

#pragma mark Metal

id<MTLTexture> MVKBufferView::getMTLTexture() {
	if (!_mtlTexture && _mtlPixelFormat) {

		// Lock and check again in case another thread has created the texture.
		lock_guard<mutex> lock(_lock);
		if (_mtlTexture) { return _mtlTexture; }

		MTLTextureUsage usage = MTLTextureUsageShaderRead;
		if ( mvkIsAnyFlagEnabled(_usage, VK_BUFFER_USAGE_2_STORAGE_TEXEL_BUFFER_BIT) ) {
			usage |= MTLTextureUsageShaderWrite;
			if (getMetalFeatures().nativeTextureAtomics && (_mtlPixelFormat == MTLPixelFormatR32Sint || _mtlPixelFormat == MTLPixelFormatR32Uint))
				usage |= MTLTextureUsageShaderAtomic;
		}
		id<MTLBuffer> mtlBuff = _buffer->getMTLBuffer();
		VkDeviceSize mtlBuffOffset = _buffer->getMTLBufferOffset() + _offset;
		@autoreleasepool {
			MTLResourceOptions opts = (mtlBuff.cpuCacheMode << MTLResourceCPUCacheModeShift) | (mtlBuff.storageMode << MTLResourceStorageModeShift);
			MTLTextureDescriptor* mtlTexDesc = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat: _mtlPixelFormat
				                                                                                      width: _textureSize.width
				                                                                            resourceOptions: opts
				                                                                                      usage: usage];
			id<MTLTexture> tex = nil;
			if (_buffer->isSparse()) {
				tex = _buffer->newSparseTexelView(mtlTexDesc, mtlBuffOffset, _mtlBytesPerRow);
				if ( !tex ) { return nil; }
				_buffer->retain();
				_isSparseView = true;
			} else {
				tex = [mtlBuff newTextureWithDescriptor: mtlTexDesc
				                                 offset: mtlBuffOffset
				                            bytesPerRow: _mtlBytesPerRow];
			}
			_device->makeResident(tex);
			_device->getLiveResources().add(tex);
			_mtlTexture = tex;
			propagateDebugName();
		}
	}
	return _mtlTexture;
}


#pragma mark Construction

MVKBufferView::MVKBufferView(MVKDevice* device, const VkBufferViewCreateInfo* pCreateInfo) : MVKVulkanAPIDeviceObject(device) {
	MVKPixelFormats* pixFmts = getPixelFormats();
    _buffer = (MVKBuffer*)pCreateInfo->buffer;
    _offset = pCreateInfo->offset;
    _mtlPixelFormat = pixFmts->getMTLPixelFormat(pCreateInfo->format);
    VkExtent2D fmtBlockSize = pixFmts->getBlockTexelSize(pCreateInfo->format);  // Pixel size of format
    size_t bytesPerBlock = pixFmts->getBytesPerBlock(pCreateInfo->format);
	_mtlTexture = nil;

	_usage = _buffer->getUsage();
	for (const auto* next = (VkBaseInStructure*)pCreateInfo->pNext; next; next = next->pNext) {
		switch (next->sType) {
			case VK_STRUCTURE_TYPE_BUFFER_USAGE_FLAGS_2_CREATE_INFO:
				// Buffer view usage should be a subset of the buffer usage.
				_usage &= ((VkBufferUsageFlags2CreateInfo*)next)->usage;
				break;
			default:
				break;
		}
	}

    // Layout texture as a 1D array of texel blocks (which are texels for non-compressed textures) that covers the bytes
    VkDeviceSize byteCount = pCreateInfo->range;
    if (byteCount == VK_WHOLE_SIZE) { byteCount = _buffer->getByteCount() - pCreateInfo->offset; }    // Remaining bytes in buffer
    size_t blockCount = byteCount / bytesPerBlock;

	_textureSize.width = uint32_t(blockCount * fmtBlockSize.width);
    _textureSize.height = 1;
    _mtlBytesPerRow = mvkAlignByteCount(byteCount, _device->getVkFormatTexelBufferAlignment(pCreateInfo->format, this));
}

// Memory detached in destructor too, as a fail-safe.
MVKBufferView::~MVKBufferView() {
	detachMemory();
}

// Overridden to detach from the resource memory when the app destroys this object.
// This object can be retained in a descriptor after the app destroys it, even
// though the descriptor can't use it. But doing so retains usuable resource memory.
void MVKBufferView::destroy() {
	detachMemory();
	MVKVulkanAPIDeviceObject::destroy();
}

// Potentially called twice, from destroy() and destructor, so ensure everything is nulled out.
void MVKBufferView::detachMemory() {
	if (id<MTLTexture> tex = _mtlTexture) {
		_device->getLiveResources().remove(tex);
		_device->removeResidency(tex);
		if (_isSparseView) { _buffer->removeSparseTexelView(tex); }
		[tex release];
		_mtlTexture = nil;
	}
	if (_isSparseView) {
		_isSparseView = false;
		_buffer->release();
	}
}
