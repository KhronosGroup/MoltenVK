/*
 * MVKBuffer.h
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

#include "MVKResource.h"
#include "MVKCommandBuffer.h"

class MVKCommandEncoder;

/** A mapping of blocks of a sparse buffer's texel buffer view's texture, to apply with the buffer's own. */
struct MVKSparseTexelViewMapping {
	id<MTLTexture> texture;	// retained
	id<MTLHeap> heap;		// retained; nil to unmap
	NSRange blocks;			// of the texture
	NSUInteger heapOffset;	// in blocks
};

#pragma mark MVKBuffer

/** Represents a Vulkan buffer. */
class MVKBuffer : public MVKResource {

public:

	/** Returns the Vulkan type of this object. */
	VkObjectType getVkObjectType() override { return VK_OBJECT_TYPE_BUFFER; }

	/** Returns the debug report object type of this object. */
	VkDebugReportObjectTypeEXT getVkDebugReportObjectType() override { return VK_DEBUG_REPORT_OBJECT_TYPE_BUFFER_EXT; }

#pragma mark Resource memory

	/** Returns the memory requirements of this resource by populating the specified structure. */
	VkResult getMemoryRequirements(VkMemoryRequirements* pMemoryRequirements);

	/** Returns the memory requirements of this resource by populating the specified structure. */
	VkResult getMemoryRequirements(VkMemoryRequirements2* pMemoryRequirements);

	/** Binds this resource to the specified offset within the specified memory allocation. */
	VkResult bindDeviceMemory(MVKDeviceMemory* mvkMem, VkDeviceSize memOffset) override;

	/** Binds this resource to the specified offset within the specified memory allocation. */
	VkResult bindDeviceMemory2(const VkBindBufferMemoryInfo* pBindInfo);

	/** Applies the specified global memory barrier. */
	void applyMemoryBarrier(MVKPipelineBarrier& barrier,
							MVKCommandEncoder* cmdEncoder,
							MVKCommandUse cmdUse) override;

	/** Applies the specified buffer memory barrier. */
	void applyBufferMemoryBarrier(MVKPipelineBarrier& barrier,
								  MVKCommandEncoder* cmdEncoder,
								  MVKCommandUse cmdUse);

    /** Returns the intended usage of this buffer. */
    VkBufferUsageFlags2 getUsage() const { return _usage; }


#pragma mark Metal

	/** Returns the Metal buffer underlying this memory allocation. */
    id<MTLBuffer> getMTLBuffer();

	/** Returns the offset at which the contents of this instance starts within the underlying Metal buffer. */
	inline NSUInteger getMTLBufferOffset() { return !_deviceMemory || _deviceMemory->getMTLHeap() ? 0 : _deviceMemoryOffset; }
    
	/** Returns the GPU address for this MTLBuffer, respecting its offset. */
	uint64_t getMTLBufferGPUAddress();

	/** Returns whether this is a sparse buffer, whose memory is bound with vkQueueBindSparse(). */
	bool isSparse() const { return _isSparse; }

	/**
	 * For a sparse buffer, records that its blocks are now mapped onto the heap from the heap offset (in blocks), or
	 * unmapped if the heap is nil, and adds the same mapping of the textures of its texel buffer views to the mappings.
	 * Called in queue order, where the buffer's own mapping is applied.
	 */
	void updateSparseBlocks(NSRange blocks, id<MTLHeap> heap, NSUInteger heapOffset,
							MVKSmallVector<MVKSparseTexelViewMapping, 4>& viewMappings);

	/** Whether a write to this buffer may need flushing before it can be read through one of its texel buffer views. */
	bool hasSparseTexelViews() const { return _sparseTexelViewCount.load(std::memory_order_relaxed) > 0; }

#pragma mark Construction
	
	MVKBuffer(MVKDevice* device, const VkBufferCreateInfo* pCreateInfo);

	~MVKBuffer() override;

	void destroy() override;

protected:
	friend class MVKDeviceMemory;

	void propagateDebugName() override;
	bool needsHostReadSync(MVKPipelineBarrier& barrier);
    bool overlaps(VkDeviceSize offset, VkDeviceSize size, VkDeviceSize &overlapOffset, VkDeviceSize &overlapSize);
	void initExternalMemory(VkExternalMemoryHandleTypeFlags handleTypes);
	void initSparse();
	void detachMemory();

	friend class MVKBufferView;
	id<MTLTexture> newSparseTexelView(MTLTextureDescriptor* mtlTexDesc, NSUInteger offset, NSUInteger byteCount);
	void removeSparseTexelView(id<MTLTexture> texture);

	VkBufferUsageFlags2 _usage;
	id<MTLBuffer> _mtlBuffer = nil;
	// A sparse buffer's blocks' heaps (retained) and offsets in them, and the textures of its texel buffer views,
	// which are mapped onto the same memory: Metal can't make a texture of a sparse buffer.
	MVKSmallVector<std::pair<id<MTLHeap>, NSUInteger>> _sparseBlocks;
	struct SparseTexelView {
		id<MTLTexture> texture;	// retained
		NSUInteger firstBlock;
		NSUInteger blockCount;
	};
	MVKSmallVector<SparseTexelView, 1> _sparseTexelViews;
	std::atomic<uint32_t> _sparseTexelViewCount = 0;
	std::mutex _sparseLock;
    std::mutex _lock;
	bool _isSparse = false;
};


#pragma mark MVKBufferView

/** Represents a Vulkan buffer view. */
class MVKBufferView : public MVKVulkanAPIDeviceObject {

public:

	/** Returns the Vulkan type of this object. */
	VkObjectType getVkObjectType() override { return VK_OBJECT_TYPE_BUFFER_VIEW; }

	/** Returns the debug report object type of this object. */
	VkDebugReportObjectTypeEXT getVkDebugReportObjectType() override { return VK_DEBUG_REPORT_OBJECT_TYPE_BUFFER_VIEW_EXT; }

#pragma mark Metal

    /** Returns a Metal texture that overlays this buffer view. */
    id<MTLTexture> getMTLTexture();


#pragma mark Construction

    MVKBufferView(MVKDevice* device, const VkBufferViewCreateInfo* pCreateInfo);

    ~MVKBufferView() override;

	void destroy() override;

protected:
	void propagateDebugName() override;
	void detachMemory();

	MVKBuffer* _buffer;
	NSUInteger _offset;
	VkBufferUsageFlags2 _usage;
	id<MTLTexture> _mtlTexture;
	MTLPixelFormat _mtlPixelFormat;
	NSUInteger _mtlBytesPerRow;
	VkExtent2D _textureSize;
	std::mutex _lock;
	bool _isSparseView = false;		// Its texture is mapped like the sparse buffer's blocks, and it retains the buffer
};

