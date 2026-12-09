/*
 * MVKCmdDraw.mm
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

#include "MVKCmdDraw.h"
#include "MVKCommandBuffer.h"
#include "MVKCommandPool.h"
#include "MVKBuffer.h"
#include "MVKPipeline.h"
#include "MVKFoundation.h"
#include "mvk_datatypes.hpp"


#pragma mark -
#pragma mark MVKCmdBindVertexBuffers

template <size_t N>
VkResult MVKCmdBindVertexBuffers<N>::setContent(MVKCommandBuffer* cmdBuff,
												uint32_t firstBinding,
												uint32_t bindingCount,
												const VkBuffer* pBuffers,
												const VkDeviceSize* pOffsets,
												const VkDeviceSize* pSizes,
												const VkDeviceSize* pStrides) {
	_firstBinding = firstBinding;
	_bindings.clear();	// Clear for reuse
    _bindings.reserve(bindingCount);
    MVKVertexMTLBufferBinding b;
    for (uint32_t bindIdx = 0; bindIdx < bindingCount; bindIdx++) {
        MVKBuffer* mvkBuffer = (MVKBuffer*)pBuffers[bindIdx];
        b.mtlBuffer = mvkBuffer->getMTLBuffer();
        b.offset = mvkBuffer->getMTLBufferOffset() + pOffsets[bindIdx];
		b.size = pSizes ? uint32_t(pSizes[bindIdx] == VK_WHOLE_SIZE ? mvkBuffer->getByteCount() - pOffsets[bindIdx] : pSizes[bindIdx]) : 0;
		b.stride = pStrides ? (uint32_t)pStrides[bindIdx] : 0;
        _bindings.push_back(b);
    }

	return VK_SUCCESS;
}
template <size_t N>
void MVKCmdBindVertexBuffers<N>::encode(MVKCommandEncoder* cmdEncoder) {
	cmdEncoder->getState().bindVertexBuffers(_firstBinding, _bindings.contents());
}

template class MVKCmdBindVertexBuffers<1>;
template class MVKCmdBindVertexBuffers<2>;
template class MVKCmdBindVertexBuffers<8>;


#pragma mark -
#pragma mark MVKCmdBindIndexBuffer

VkResult MVKCmdBindIndexBuffer::setContent(MVKCommandBuffer* cmdBuff,
										   VkBuffer buffer,
										   VkDeviceSize offset,
										   VkIndexType indexType) {
	return setContent(cmdBuff, buffer, offset, VK_WHOLE_SIZE, indexType);
}

VkResult MVKCmdBindIndexBuffer::setContent(MVKCommandBuffer* cmdBuff,
										   VkBuffer buffer,
										   VkDeviceSize offset,
										   VkDeviceSize size,
										   VkIndexType indexType) {
	_binding.vkIndexType = indexType;
	_binding.mtlIndexType = mvkMTLIndexTypeFromVkIndexType(indexType);

	MVKBuffer* mvkBuffer = (MVKBuffer*)buffer;
	if (mvkBuffer) {
		_binding.mtlBuffer = mvkBuffer->getMTLBuffer();
		_binding.offset = mvkBuffer->getMTLBufferOffset() + offset;
		_binding.size = size == VK_WHOLE_SIZE ? mvkBuffer->getByteCount() - offset : size;
	} else {
		_binding.mtlBuffer = nullptr;
		// Must be 0 for null buffer.
		_binding.offset = 0;
		_binding.size = size == VK_WHOLE_SIZE ? mvkMTLIndexTypeSizeInBytes((MTLIndexType)_binding.mtlIndexType) : size;
	}

	return VK_SUCCESS;
}

void MVKCmdBindIndexBuffer::encode(MVKCommandEncoder* cmdEncoder) {
    if (_binding.mtlBuffer == nullptr) {
        // In the null buffer case, offset must be 0, and since we don't support nullDescriptor, the indices are undefined.
        // Thus, we can use a simple temporary buffer to stand in for the index buffer here.
        const auto* placeholderBuffer = cmdEncoder->getTempMTLBuffer(_binding.size);
        _binding.mtlBuffer = placeholderBuffer->_mtlBuffer;
        _binding.offset = placeholderBuffer->_offset;
    }

    cmdEncoder->getState().bindIndexBuffer(_binding);
}


#pragma mark -
#pragma mark MVKCmdDraw

VkResult MVKCmdDraw::setContent(MVKCommandBuffer* cmdBuff,
								uint32_t vertexCount,
								uint32_t instanceCount,
								uint32_t firstVertex,
								uint32_t firstInstance,
								uint32_t drawIndex) {
	_vertexCount = vertexCount;
	_instanceCount = instanceCount;
	_firstVertex = firstVertex;
	_firstInstance = firstInstance;
	_drawIndex = drawIndex;

    // Validate
    if ((_firstInstance != 0) && !(cmdBuff->getMetalFeatures().baseVertexInstanceDrawing)) {
        return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDraw(): The current device does not support drawing with a non-zero base instance.");
    }

	return VK_SUCCESS;
}

// Populates and encodes a MVKCmdDrawIndexedIndirect command, after populating indexed indirect buffers.
void MVKCmdDraw::encodeIndexedIndirect(MVKCommandEncoder* cmdEncoder) {

	// Create an indexed indirect buffer and populate it from the draw arguments.
	uint32_t indirectIdxBuffStride = sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
	auto* indirectIdxBuff = cmdEncoder->getTempMTLBuffer(indirectIdxBuffStride);
	auto* pIndArg = (MTLDrawIndexedPrimitivesIndirectArguments*)indirectIdxBuff->getContents();
	pIndArg->indexCount = _vertexCount;
	// let the indirect index point to the beginning of vertex index buffer below
	pIndArg->indexStart = 0;
	pIndArg->baseVertex = 0;
	pIndArg->instanceCount = _instanceCount;
	pIndArg->baseInstance = _firstInstance;

	// Create an index buffer populated with synthetic indexes.
	// Start populating indexes directly from the beginning and align with corresponding vertexes by adding _firstVertex
	MTLIndexType mtlIdxType = MTLIndexTypeUInt32;
	auto* vtxIdxBuff = cmdEncoder->getTempMTLBuffer(mvkMTLIndexTypeSizeInBytes(mtlIdxType) * _vertexCount);
	auto* pIdxBuff = (uint32_t*)vtxIdxBuff->getContents();

	for (uint32_t idx = 0; idx < _vertexCount; idx++) {
		pIdxBuff[idx] = _firstVertex + idx;
	}

	MVKIndexMTLBufferBinding ibb;
	ibb.mtlIndexType = mtlIdxType;
	ibb.mtlBuffer = vtxIdxBuff->_mtlBuffer;
	ibb.offset = vtxIdxBuff->_offset;
	ibb.size = vtxIdxBuff->_length;

	MVKCmdDrawIndexedIndirect diiCmd;
	diiCmd.setContent(cmdEncoder->_cmdBuffer,
					  indirectIdxBuff->_mtlBuffer,
					  indirectIdxBuff->_offset,
					  1,
					  indirectIdxBuffStride);
	diiCmd.encode(cmdEncoder, ibb);
}

void MVKCmdDraw::encode(MVKCommandEncoder* cmdEncoder) {

	if (_vertexCount == 0 || _instanceCount == 0) { return; }	// Nothing to do.

	cmdEncoder->restartMetalRenderPassIfNeeded();

	auto* pipeline = cmdEncoder->getGraphicsPipeline();
	auto& mtlFeats = cmdEncoder->getMetalFeatures();
	auto& dvcLimits = cmdEncoder->getDeviceProperties().limits;

	// Metal doesn't support triangle fans, so encode it as triangles via an indexed indirect triangles command instead.
	if (pipeline->getVkPrimitiveTopology() == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN) {
		encodeIndexedIndirect(cmdEncoder);
		return;
	}

    cmdEncoder->_isIndexedDraw = false;

	MVKPiplineStages stages;
    pipeline->getStages(stages);

    const MVKMTLBufferAllocation* vtxOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcPatchOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcLevelBuff = nullptr;
    const MVKMTLBufferAllocation* tempDrawIDBuff = nullptr;
	struct {
		uint32_t inControlPointCount = 0;
		uint32_t patchCount = 0;
	} tessParams;
    uint32_t outControlPointCount = 0;
    if (pipeline->isTessellationPipeline()) {
        tessParams.inControlPointCount = cmdEncoder->getVkGraphics().getPatchControlPoints();
        outControlPointCount = pipeline->getOutputControlPointCount();
        tessParams.patchCount = mvkCeilingDivide(_vertexCount, tessParams.inControlPointCount) * _instanceCount;
    }
    if (pipeline->needsDrawIdBuffer()) {
        tempDrawIDBuff = cmdEncoder->getTempMTLBuffer(sizeof(uint32_t));

        // Zero for a single draw, or the index of this draw within a vkCmdDrawMulti*EXT() call.
        *(uint32_t*)tempDrawIDBuff->getContents() = _drawIndex;
    }
    for (uint32_t s : stages) {
        auto stage = MVKGraphicsStage(s);
        cmdEncoder->finalizeDrawState(stage);	// Ensure all updated state has been submitted to Metal

		if ( !pipeline->hasValidMTLPipelineStates() ) { return; }	// Abort if this pipeline stage could not be compiled.

		id<MTLComputeCommandEncoder> mtlTessCtlEncoder = nil;

		switch (stage) {
            case kMVKGraphicsStageVertex: {
                mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                if (pipeline->needsVertexOutputBuffer()) {
                    vtxOutBuff = cmdEncoder->getTempMTLBuffer(_vertexCount * _instanceCount * 4 * dvcLimits.maxVertexOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                          offset: vtxOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Output]];
                }
                if (pipeline->needsDrawIdBuffer()) {
                    [mtlTessCtlEncoder setBuffer: tempDrawIDBuff->_mtlBuffer
                                          offset: tempDrawIDBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                }
				[mtlTessCtlEncoder setStageInRegion: MTLRegionMake2D(_firstVertex, _firstInstance, _vertexCount, _instanceCount)];
				// If there are vertex bindings with a zero vertex divisor, I need to offset them by
				// _firstInstance * stride, since that is the expected behaviour for a divisor of 0.
                cmdEncoder->getState().offsetZeroDivisorVertexBuffers(*cmdEncoder, stage, pipeline, _firstInstance);
				id<MTLComputePipelineState> vtxState = pipeline->getTessVertexStageState();
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlTessCtlEncoder dispatchThreads: MTLSizeMake(_vertexCount, _instanceCount, 1)
					             threadsPerThreadgroup: MTLSizeMake(vtxState.threadExecutionWidth, 1, 1)];
				} else {
					[mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide(_vertexCount, vtxState.threadExecutionWidth), _instanceCount, 1)
                                      threadsPerThreadgroup: MTLSizeMake(vtxState.threadExecutionWidth, 1, 1)];
				}
                break;
			}
            case kMVKGraphicsStageTessControl: {
                mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                if (pipeline->needsTessCtlOutputBuffer()) {
                    tcOutBuff = cmdEncoder->getTempMTLBuffer(outControlPointCount * tessParams.patchCount * 4 * dvcLimits.maxTessellationControlPerVertexOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: tcOutBuff->_mtlBuffer
                                          offset: tcOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::Output]];
                }
                if (pipeline->needsTessCtlPatchOutputBuffer()) {
                    tcPatchOutBuff = cmdEncoder->getTempMTLBuffer(tessParams.patchCount * 4 * dvcLimits.maxTessellationControlPerPatchOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: tcPatchOutBuff->_mtlBuffer
                                          offset: tcPatchOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::PatchOutput]];
                }
                tcLevelBuff = cmdEncoder->getTempMTLBuffer(tessParams.patchCount * sizeof(MTLQuadTessellationFactorsHalf), true);
                [mtlTessCtlEncoder setBuffer: tcLevelBuff->_mtlBuffer
                                      offset: tcLevelBuff->_offset
                                     atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::TessLevel]];
                cmdEncoder->setComputeBytes(mtlTessCtlEncoder,
                                            &tessParams,
                                            sizeof(tessParams),
                                            pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::IndirectParams]);
                if (pipeline->needsVertexOutputBuffer()) {
                    [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                          offset: vtxOutBuff->_offset
                                         atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessCtlInputBufferBinding)];
                }
				
				NSUInteger sgSize = pipeline->getTessControlStageState().threadExecutionWidth;
				NSUInteger wgSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
				while (wgSize > dvcLimits.maxComputeWorkGroupSize[0]) {
					sgSize >>= 1;
					wgSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
				}
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlTessCtlEncoder dispatchThreads: MTLSizeMake(tessParams.patchCount * outControlPointCount, 1, 1)
								 threadsPerThreadgroup: MTLSizeMake(wgSize, 1, 1)];
				} else {
					[mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide(tessParams.patchCount * outControlPointCount, wgSize), 1, 1)
									  threadsPerThreadgroup: MTLSizeMake(wgSize, 1, 1)];
				}
                // Running this stage prematurely ended the render pass, so we have to start it up again.
                // TODO: On iOS, maybe we could use a tile shader to avoid this.
                cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
                break;
			}
            case kMVKGraphicsStageRasterization:
                if (pipeline->isTessellationPipeline()) {
                    if (pipeline->needsTessCtlOutputBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcOutBuff->_mtlBuffer
                                                                offset: tcOutBuff->_offset
                                                               atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalInputBufferBinding)];
                    }
                    if (pipeline->needsTessCtlPatchOutputBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcPatchOutBuff->_mtlBuffer
                                                                offset: tcPatchOutBuff->_offset
                                                               atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalPatchInputBufferBinding)];
                    }
                    [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcLevelBuff->_mtlBuffer
                                                            offset: tcLevelBuff->_offset
                                                           atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalLevelBufferBinding)];
                    [cmdEncoder->_mtlRenderEncoder setTessellationFactorBuffer: tcLevelBuff->_mtlBuffer
                                                                        offset: tcLevelBuff->_offset
                                                                instanceStride: 0];
                    [cmdEncoder->_mtlRenderEncoder drawPatches: outControlPointCount
                                                    patchStart: 0
                                                    patchCount: tessParams.patchCount
                                              patchIndexBuffer: nil
                                        patchIndexBufferOffset: 0
                                                 instanceCount: 1
                                                  baseInstance: 0];
                } else {
                    MVKRenderSubpass* subpass = cmdEncoder->getSubpass();
                    uint32_t viewCount = subpass->isMultiview() ? subpass->getViewCountInMetalPass(cmdEncoder->getMultiviewPassIndex()) : 1;
                    uint32_t instanceCount = _instanceCount * viewCount;
                    cmdEncoder->getState().offsetZeroDivisorVertexBuffers(*cmdEncoder, stage, pipeline, _firstInstance);
                    if (pipeline->needsDrawIdBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tempDrawIDBuff->_mtlBuffer
                                                                offset: tempDrawIDBuff->_offset
                                                               atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                    }
                    if (mtlFeats.baseVertexInstanceDrawing) {
                        [cmdEncoder->_mtlRenderEncoder drawPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                          vertexStart: _firstVertex
                                                          vertexCount: _vertexCount
                                                        instanceCount: instanceCount
                                                         baseInstance: _firstInstance];
                    } else {
                        [cmdEncoder->_mtlRenderEncoder drawPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                          vertexStart: _firstVertex
                                                          vertexCount: _vertexCount
                                                        instanceCount: instanceCount];
                    }
                }
                break;
        }
    }
}


#pragma mark -
#pragma mark MVKCmdDrawIndexed

VkResult MVKCmdDrawIndexed::setContent(MVKCommandBuffer* cmdBuff,
									   uint32_t indexCount,
									   uint32_t instanceCount,
									   uint32_t firstIndex,
									   int32_t vertexOffset,
									   uint32_t firstInstance,
									   uint32_t drawIndex) {
	_indexCount = indexCount;
	_instanceCount = instanceCount;
	_firstIndex = firstIndex;
	_vertexOffset = vertexOffset;
	_firstInstance = firstInstance;
	_drawIndex = drawIndex;

    // Validate
	auto& mtlFeats = cmdBuff->getMetalFeatures();
    if ((_firstInstance != 0) && !(mtlFeats.baseVertexInstanceDrawing)) {
        return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndexed(): The current device does not support drawing with a non-zero base instance.");
    }
    if ((_vertexOffset != 0) && !(mtlFeats.baseVertexInstanceDrawing)) {
        return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndexed(): The current device does not support drawing with a non-zero base vertex.");
    }

	return VK_SUCCESS;
}

// Populates and encodes a MVKCmdDrawIndexedIndirect command, after populating an indexed indirect buffer.
void MVKCmdDrawIndexed::encodeIndexedIndirect(MVKCommandEncoder* cmdEncoder) {

	// Create an indexed indirect buffer and populate it from the draw arguments.
	uint32_t indirectIdxBuffStride = sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
	auto* indirectIdxBuff = cmdEncoder->getTempMTLBuffer(indirectIdxBuffStride);
	auto* pIndArg = (MTLDrawIndexedPrimitivesIndirectArguments*)indirectIdxBuff->getContents();
	pIndArg->indexCount = _indexCount;
	pIndArg->indexStart = _firstIndex;
	pIndArg->baseVertex = _vertexOffset;
	pIndArg->instanceCount = _instanceCount;
	pIndArg->baseInstance = _firstInstance;

	MVKCmdDrawIndexedIndirect diiCmd;
	diiCmd.setContent(cmdEncoder->_cmdBuffer,
					  indirectIdxBuff->_mtlBuffer,
					  indirectIdxBuff->_offset,
					  1,
					  indirectIdxBuffStride);
	diiCmd.encode(cmdEncoder);
}

static const MVKMTLBufferAllocation* convertUint8IndexBuffer(MVKCommandEncoder* cmdEncoder, const MVKIndexMTLBufferBinding& ibb) {
    // Copy 8-bit indices into 16-bit index buffer compatible with Metal.
    const auto numIndices = ibb.size;
    auto* uint16Buf = cmdEncoder->getTempMTLBuffer(numIndices * 2);

    cmdEncoder->encodeStoreActions(true);

    // Determine the number of full threadgroups we can dispatch to cover the buffer content efficiently.
    // Some GPU's report different values for max threadgroup width between the pipeline state and device,
    // so conservatively use the minimum of these two reported values.
    id<MTLComputePipelineState> cps = cmdEncoder->getCommandEncodingPool()->getConvertUint8IndicesMTLComputePipelineState();
    NSUInteger tgWidth = std::min(cps.maxTotalThreadsPerThreadgroup, cmdEncoder->getMTLDevice().maxThreadsPerThreadgroup.width);
    NSUInteger tgCount = numIndices / tgWidth;

    MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
    id<MTLComputeCommandEncoder> mtlComputeEnc = cmdEncoder->getMTLComputeEncoder(kMVKCommandConvertUint8Indices);
    state.bindPipeline(mtlComputeEnc, cps);
    state.bindBuffer(mtlComputeEnc, ibb.mtlBuffer, ibb.offset, 0);
    state.bindBuffer(mtlComputeEnc, uint16Buf->_mtlBuffer, uint16Buf->_offset, 1);

    // Run as many full threadgroups as will fit into the buffer content.
    if (tgCount > 0) {
        [mtlComputeEnc dispatchThreadgroups: MTLSizeMake(tgCount, 1, 1)
                       threadsPerThreadgroup: MTLSizeMake(tgWidth, 1, 1)];
    }

    // If there is left-over buffer content after running full threadgroups, or if the buffer content
    // fits within a single threadgroup, run a single partial threadgroup of the appropriate size.
    auto remainderIndexCount = numIndices % tgWidth;
    if (remainderIndexCount > 0) {
        if (tgCount > 0) {
            const auto indicesConverted = tgCount * tgWidth;
            state.bindBuffer(mtlComputeEnc, ibb.mtlBuffer, ibb.offset + indicesConverted, 0);
            state.bindBuffer(mtlComputeEnc, uint16Buf->_mtlBuffer, uint16Buf->_offset + indicesConverted * 2, 1);
        }
        [mtlComputeEnc dispatchThreadgroups: MTLSizeMake(1, 1, 1)
                       threadsPerThreadgroup: MTLSizeMake(remainderIndexCount, 1, 1)];
    }

    // Running this stage prematurely ended the render pass, so we have to start it up again.
    cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);

    return uint16Buf;
}

void MVKCmdDrawIndexed::encode(MVKCommandEncoder* cmdEncoder) {

	if (_indexCount == 0 || _instanceCount == 0) { return; }	// Nothing to do.

	cmdEncoder->restartMetalRenderPassIfNeeded();

	auto* pipeline = cmdEncoder->getGraphicsPipeline();
	auto& mtlFeats = cmdEncoder->getMetalFeatures();
	auto& dvcLimits = cmdEncoder->getDeviceProperties().limits;

	// Metal doesn't support triangle fans, so encode it as triangles via an indexed indirect triangles command instead.
	if (pipeline->getVkPrimitiveTopology() == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN) {
		encodeIndexedIndirect(cmdEncoder);
		return;
	}

    cmdEncoder->_isIndexedDraw = true;

	MVKPiplineStages stages;
    pipeline->getStages(stages);

    MVKIndexMTLBufferBinding ibb = cmdEncoder->getVkGraphics()._indexBuffer;
    if (ibb.vkIndexType == VK_INDEX_TYPE_UINT8) {
        auto* converted = convertUint8IndexBuffer(cmdEncoder, ibb);
        ibb.mtlBuffer = converted->_mtlBuffer;
        ibb.offset = converted->_offset;
    }

    size_t idxSize = mvkMTLIndexTypeSizeInBytes((MTLIndexType)ibb.mtlIndexType);
    VkDeviceSize idxBuffOffset = ibb.offset + (_firstIndex * idxSize);

    const MVKMTLBufferAllocation* vtxOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcPatchOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcLevelBuff = nullptr;
    const MVKMTLBufferAllocation* tempDrawIDBuff = nullptr;
	struct {
		uint32_t inControlPointCount = 0;
		uint32_t patchCount = 0;
	} tessParams;
    uint32_t outControlPointCount = 0;
    if (pipeline->isTessellationPipeline()) {
        tessParams.inControlPointCount = cmdEncoder->getVkGraphics().getPatchControlPoints();
        outControlPointCount = pipeline->getOutputControlPointCount();
        tessParams.patchCount = mvkCeilingDivide(_indexCount, tessParams.inControlPointCount) * _instanceCount;
    }
    if (pipeline->needsDrawIdBuffer()) {
        tempDrawIDBuff = cmdEncoder->getTempMTLBuffer(sizeof(uint32_t));

        // Zero for a single draw, or the index of this draw within a vkCmdDrawMulti*EXT() call.
        *(uint32_t*)tempDrawIDBuff->getContents() = _drawIndex;
    }
    for (uint32_t s : stages) {
        auto stage = MVKGraphicsStage(s);
        id<MTLComputeCommandEncoder> mtlTessCtlEncoder = nil;
        cmdEncoder->finalizeDrawState(stage);	// Ensure all updated state has been submitted to Metal

		if ( !pipeline->hasValidMTLPipelineStates() ) { return; }	// Abort if this pipeline stage could not be compiled.

        switch (stage) {
            case kMVKGraphicsStageVertex: {
                mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                if (pipeline->needsVertexOutputBuffer()) {
                    vtxOutBuff = cmdEncoder->getTempMTLBuffer(_indexCount * _instanceCount * 4 * dvcLimits.maxVertexOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                          offset: vtxOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Output]];
                }
                if (pipeline->needsDrawIdBuffer()) {
                    [mtlTessCtlEncoder setBuffer: tempDrawIDBuff->_mtlBuffer
                                          offset: tempDrawIDBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                }
				[mtlTessCtlEncoder setBuffer: ibb.mtlBuffer
                                      offset: idxBuffOffset
                                     atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Index]];
				[mtlTessCtlEncoder setStageInRegion: MTLRegionMake2D(_vertexOffset, _firstInstance, _indexCount, _instanceCount)];
				// If there are vertex bindings with a zero vertex divisor, I need to offset them by
				// _firstInstance * stride, since that is the expected behaviour for a divisor of 0.
                cmdEncoder->getState().offsetZeroDivisorVertexBuffers(*cmdEncoder, stage, pipeline, _firstInstance);
				id<MTLComputePipelineState> vtxState = ibb.mtlIndexType == MTLIndexTypeUInt16 ? pipeline->getTessVertexStageIndex16State() : pipeline->getTessVertexStageIndex32State();
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlTessCtlEncoder dispatchThreads: MTLSizeMake(_indexCount, _instanceCount, 1)
					             threadsPerThreadgroup: MTLSizeMake(vtxState.threadExecutionWidth, 1, 1)];
				} else {
					[mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide(_indexCount, vtxState.threadExecutionWidth), _instanceCount, 1)
                                      threadsPerThreadgroup: MTLSizeMake(vtxState.threadExecutionWidth, 1, 1)];
				}
                break;
			}
            case kMVKGraphicsStageTessControl: {
                mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                if (pipeline->needsTessCtlOutputBuffer()) {
                    tcOutBuff = cmdEncoder->getTempMTLBuffer(outControlPointCount * tessParams.patchCount * 4 * dvcLimits.maxTessellationControlPerVertexOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: tcOutBuff->_mtlBuffer
                                          offset: tcOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::Output]];
                }
                if (pipeline->needsTessCtlPatchOutputBuffer()) {
                    tcPatchOutBuff = cmdEncoder->getTempMTLBuffer(tessParams.patchCount * 4 * dvcLimits.maxTessellationControlPerPatchOutputComponents, true);
                    [mtlTessCtlEncoder setBuffer: tcPatchOutBuff->_mtlBuffer
                                          offset: tcPatchOutBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::PatchOutput]];
                }
                tcLevelBuff = cmdEncoder->getTempMTLBuffer(tessParams.patchCount * sizeof(MTLQuadTessellationFactorsHalf), true);
                [mtlTessCtlEncoder setBuffer: tcLevelBuff->_mtlBuffer
                                      offset: tcLevelBuff->_offset
                                     atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::TessLevel]];
                cmdEncoder->setComputeBytes(mtlTessCtlEncoder,
                                            &tessParams,
                                            sizeof(tessParams),
                                            pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::IndirectParams]);
                if (pipeline->needsVertexOutputBuffer()) {
                    [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                          offset: vtxOutBuff->_offset
                                         atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessCtlInputBufferBinding)];
                }
				// The vertex shader produced output in the correct order, so there's no need to use
				// an index buffer here.
				NSUInteger sgSize = pipeline->getTessControlStageState().threadExecutionWidth;
				NSUInteger wgSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
				while (wgSize > dvcLimits.maxComputeWorkGroupSize[0]) {
					sgSize >>= 1;
					wgSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
				}
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlTessCtlEncoder dispatchThreads: MTLSizeMake(tessParams.patchCount * outControlPointCount, 1, 1)
								 threadsPerThreadgroup: MTLSizeMake(wgSize, 1, 1)];
				} else {
					[mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide(tessParams.patchCount * outControlPointCount, wgSize), 1, 1)
									  threadsPerThreadgroup: MTLSizeMake(wgSize, 1, 1)];
				}
                // Running this stage prematurely ended the render pass, so we have to start it up again.
                // TODO: On iOS, maybe we could use a tile shader to avoid this.
                cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
                break;
			}
            case kMVKGraphicsStageRasterization:
                if (pipeline->isTessellationPipeline()) {
                    if (pipeline->needsTessCtlOutputBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcOutBuff->_mtlBuffer
                                                                offset: tcOutBuff->_offset
                                                               atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalInputBufferBinding)];
                    }
                    if (pipeline->needsTessCtlPatchOutputBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcPatchOutBuff->_mtlBuffer
                                                                offset: tcPatchOutBuff->_offset
                                                               atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalPatchInputBufferBinding)];
                    }
                    [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcLevelBuff->_mtlBuffer
                                                            offset: tcLevelBuff->_offset
                                                           atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalLevelBufferBinding)];
                    [cmdEncoder->_mtlRenderEncoder setTessellationFactorBuffer: tcLevelBuff->_mtlBuffer
                                                                        offset: tcLevelBuff->_offset
                                                                instanceStride: 0];
                    // The tessellation control shader produced output in the correct order, so there's no need to use
                    // an index buffer here.
                    [cmdEncoder->_mtlRenderEncoder drawPatches: outControlPointCount
                                                    patchStart: 0
                                                    patchCount: tessParams.patchCount
                                              patchIndexBuffer: nil
                                        patchIndexBufferOffset: 0
                                                 instanceCount: 1
                                                  baseInstance: 0];
                } else {
                    MVKRenderSubpass* subpass = cmdEncoder->getSubpass();
                    uint32_t viewCount = subpass->isMultiview() ? subpass->getViewCountInMetalPass(cmdEncoder->getMultiviewPassIndex()) : 1;
                    uint32_t instanceCount = _instanceCount * viewCount;
                    cmdEncoder->getState().offsetZeroDivisorVertexBuffers(*cmdEncoder, stage, pipeline, _firstInstance);
                    if (pipeline->needsDrawIdBuffer()) {
                        [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tempDrawIDBuff->_mtlBuffer
                                                                offset: tempDrawIDBuff->_offset
                                                               atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                    }
                    if (mtlFeats.baseVertexInstanceDrawing) {
                        [cmdEncoder->_mtlRenderEncoder drawIndexedPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                                  indexCount: _indexCount
                                                                   indexType: (MTLIndexType)ibb.mtlIndexType
                                                                 indexBuffer: ibb.mtlBuffer
                                                           indexBufferOffset: idxBuffOffset
                                                               instanceCount: instanceCount
                                                                  baseVertex: _vertexOffset
                                                                baseInstance: _firstInstance];
                    } else {
                        [cmdEncoder->_mtlRenderEncoder drawIndexedPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                                  indexCount: _indexCount
                                                                   indexType: (MTLIndexType)ibb.mtlIndexType
                                                                 indexBuffer: ibb.mtlBuffer
                                                           indexBufferOffset: idxBuffOffset
                                                               instanceCount: instanceCount];
                    }
                }
                break;
        }
    }
}


// This is totally arbitrary, but we're forced to do this because we don't know how many vertices
// there are at encoding time. And this will probably be inadequate for large instanced draws.
// TODO: Consider breaking up such draws using different base instance values. But this will
// require yet more munging of the indirect buffers...
static const uint32_t kMVKMaxDrawIndirectVertexCount = 1024 * KIBI;

static const MVKMTLBufferAllocation* encodeIndirectCountConversion(
		MVKCommandEncoder* cmdEncoder,
		id<MTLBuffer> indirectBuffer,
		VkDeviceSize indirectBufferOffset,
		uint32_t indirectBufferStride,
		id<MTLBuffer> countBuffer,
		VkDeviceSize countBufferOffset,
		uint32_t drawCount,
		bool indexed) {
	VkDeviceSize commandSize = indexed ? sizeof(MTLDrawIndexedPrimitivesIndirectArguments) : sizeof(MTLDrawPrimitivesIndirectArguments);
	auto* convertedBuffer = cmdEncoder->getTempMTLBuffer(commandSize * drawCount, true);

	cmdEncoder->encodeStoreActions(true);
	auto* computeEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
	MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
	id<MTLComputePipelineState> pipeline = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectCountConvertBuffersMTLComputePipelineState(indexed);
	state.bindPipeline(computeEncoder, pipeline);
	state.bindBuffer(computeEncoder, indirectBuffer, indirectBufferOffset, 0);
	state.bindBuffer(computeEncoder, convertedBuffer->_mtlBuffer, convertedBuffer->_offset, 1);
	state.bindStructBytes(computeEncoder, &indirectBufferStride, 2);
	state.bindStructBytes(computeEncoder, &drawCount, 3);
	state.bindBuffer(computeEncoder, countBuffer, countBufferOffset, 4);

	NSUInteger threadWidth = pipeline.threadExecutionWidth;
	if (cmdEncoder->getMetalFeatures().nonUniformThreadgroups) {
		[computeEncoder dispatchThreads: MTLSizeMake(drawCount, 1, 1)
						threadsPerThreadgroup: MTLSizeMake(threadWidth, 1, 1)];
	} else {
		[computeEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(drawCount, threadWidth), 1, 1)
						  threadsPerThreadgroup: MTLSizeMake(threadWidth, 1, 1)];
	}
	cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
	return convertedBuffer;
}

typedef struct MVKIndirectZeroDivisorVertexBuffer {
	uint32_t mtlBufferIndex;
	uint32_t stride;
	const MVKMTLBufferAllocation* allocation;
} MVKIndirectZeroDivisorVertexBuffer;

typedef MVKSmallVector<MVKIndirectZeroDivisorVertexBuffer, 4> MVKIndirectZeroDivisorVertexBuffers;

static MVKIndirectZeroDivisorVertexBuffers encodeIndirectZeroDivisorVertexBufferCopies(
		MVKCommandEncoder* cmdEncoder,
		MVKGraphicsPipeline* pipeline,
		id<MTLBuffer> indirectBuffer,
		VkDeviceSize indirectBufferOffset,
		uint32_t indirectBufferStride,
		uint32_t drawCount,
		bool indexed) {
	MVKIndirectZeroDivisorVertexBuffers copiedBuffers;
	auto bindings = pipeline->getZeroDivisorVertexBindings();
	if (drawCount == 0 || bindings.size() == 0) { return copiedBuffers; }

	cmdEncoder->encodeStoreActions(true);
	auto* computeEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
	MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
	id<MTLComputePipelineState> computePipeline = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectCopyZeroDivisorVertexBuffersMTLComputePipelineState();
	uint32_t baseInstanceOffset = indexed ? 16 : 12;
	state.bindPipeline(computeEncoder, computePipeline);

	for (const auto& binding : bindings) {
		uint32_t sourceBinding = binding.first;
		VkDeviceSize translationOffset = 0;
		for (const auto& translatedBinding : pipeline->getTranslatedVertexBindings()) {
			if (translatedBinding.translationBinding == binding.first) {
				sourceBinding = translatedBinding.binding;
				translationOffset = translatedBinding.translationOffset;
				break;
			}
		}
		const auto& sourceBuffer = cmdEncoder->getVkGraphics()._vertexBuffers[sourceBinding];
		uint32_t vertexStride = pipeline->getDynamicStateFlags().has(MVKRenderStateFlag::VertexStride) ? sourceBuffer.stride : binding.second;
		if (vertexStride == 0) { continue; }
		if (sourceBuffer.mtlBuffer == nil) { continue; }

		auto* copiedBuffer = cmdEncoder->getTempMTLBuffer((NSUInteger)drawCount * vertexStride, true);
		copiedBuffers.push_back({pipeline->getMetalBufferIndexForVertexAttributeBinding(binding.first), vertexStride, copiedBuffer});
		state.bindBuffer(computeEncoder, indirectBuffer, indirectBufferOffset, 0);
		state.bindBuffer(computeEncoder, sourceBuffer.mtlBuffer, sourceBuffer.offset + translationOffset, 1);
		state.bindBuffer(computeEncoder, copiedBuffer->_mtlBuffer, copiedBuffer->_offset, 2);
		state.bindStructBytes(computeEncoder, &indirectBufferStride, 3);
		state.bindStructBytes(computeEncoder, &drawCount, 4);
		state.bindStructBytes(computeEncoder, &vertexStride, 5);
		state.bindStructBytes(computeEncoder, &baseInstanceOffset, 6);
		if (cmdEncoder->getMetalFeatures().nonUniformThreadgroups) {
			[computeEncoder dispatchThreads: MTLSizeMake((NSUInteger)drawCount * vertexStride, 1, 1)
					 threadsPerThreadgroup: MTLSizeMake(computePipeline.threadExecutionWidth, 1, 1)];
		} else {
			[computeEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>((NSUInteger)drawCount * vertexStride, computePipeline.threadExecutionWidth), 1, 1)
					  threadsPerThreadgroup: MTLSizeMake(computePipeline.threadExecutionWidth, 1, 1)];
		}
	}

	cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
	return copiedBuffers;
}

static void bindIndirectZeroDivisorVertexBuffers(MVKCommandEncoder* cmdEncoder,
																					 MVKGraphicsStage stage,
																					 const MVKIndirectZeroDivisorVertexBuffers& copiedBuffers,
																					 uint32_t drawIndex) {
	for (const auto& copiedBuffer : copiedBuffers) {
		NSUInteger offset = copiedBuffer.allocation->_offset + (NSUInteger)drawIndex * copiedBuffer.stride;
		switch (stage) {
			case kMVKGraphicsStageVertex:
				[cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl) setBuffer: copiedBuffer.allocation->_mtlBuffer
																								 offset: offset
																								atIndex: copiedBuffer.mtlBufferIndex];
				break;
			case kMVKGraphicsStageRasterization:
				[cmdEncoder->_mtlRenderEncoder setVertexBuffer: copiedBuffer.allocation->_mtlBuffer
																							  offset: offset
																							 atIndex: copiedBuffer.mtlBufferIndex];
				break;
			default:
				assert(false);
				break;
		}
	}
}

#pragma mark -
#pragma mark MVKCmdDrawIndirect

VkResult MVKCmdDrawIndirect::setContent(MVKCommandBuffer* cmdBuff,
										VkBuffer buffer,
										VkDeviceSize offset,
										uint32_t drawCount,
										uint32_t stride) {
	MVKBuffer* mvkBuffer = (MVKBuffer*)buffer;
	return setContent(cmdBuff, mvkBuffer->getMTLBuffer(), mvkBuffer->getMTLBufferOffset() + offset, drawCount, stride);
}

VkResult MVKCmdDrawIndirect::setContent(MVKCommandBuffer* cmdBuff,
										id<MTLBuffer> indirectMTLBuff,
										VkDeviceSize indirectMTLBuffOffset,
										uint32_t drawCount,
										uint32_t stride) {
	_mtlIndirectBuffer = indirectMTLBuff;
	_mtlIndirectBufferOffset = indirectMTLBuffOffset;
	_mtlIndirectBufferStride = stride;
	_drawCount = drawCount;
	_mtlCountBuffer = nil;
	_mtlCountBufferOffset = 0;

    // Validate
	auto& mtlFeats = cmdBuff->getMetalFeatures();
    if ( !mtlFeats.indirectDrawing ) {
        return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndirect(): The current device does not support indirect drawing.");
    }
	if (cmdBuff->_lastTessellationPipeline && !mtlFeats.indirectTessellationDrawing) {
		return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndirect(): The current device does not support indirect tessellated drawing.");
	}

	return VK_SUCCESS;
}

VkResult MVKCmdDrawIndirect::setContent(MVKCommandBuffer* cmdBuff,
											VkBuffer buffer,
											VkDeviceSize offset,
											VkBuffer countBuffer,
											VkDeviceSize countBufferOffset,
											uint32_t maxDrawCount,
											uint32_t stride) {
	VkResult result = setContent(cmdBuff, buffer, offset, maxDrawCount, stride);
	if (result != VK_SUCCESS) {
		return result;
	}
	MVKBuffer* mvkCountBuffer = (MVKBuffer*)countBuffer;
	_mtlCountBuffer = mvkCountBuffer->getMTLBuffer();
	_mtlCountBufferOffset = mvkCountBuffer->getMTLBufferOffset() + countBufferOffset;
	return VK_SUCCESS;
}

// Populates and encodes a MVKCmdDrawIndexedIndirect command, after populating indexed indirect buffers.
void MVKCmdDrawIndirect::encodeIndexedIndirect(MVKCommandEncoder* cmdEncoder,
														 id<MTLBuffer> indirectBuffer,
														 VkDeviceSize indirectBufferOffset,
														 uint32_t indirectBufferStride) {

	// Create an indexed indirect buffer to be populated from the non-indexed indirect buffer.
	uint32_t indirectIdxBuffStride = sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
	auto* indirectIdxBuff = cmdEncoder->getTempMTLBuffer(indirectIdxBuffStride * _drawCount, true);

	// Create an index buffer to be populated with synthetic indexes.
	MTLIndexType mtlIdxType = MTLIndexTypeUInt32;
	auto* vtxIdxBuff = cmdEncoder->getTempMTLBuffer(mvkMTLIndexTypeSizeInBytes(mtlIdxType) * kMVKMaxDrawIndirectVertexCount, true);
	MVKIndexMTLBufferBinding ibb;
	ibb.mtlIndexType = mtlIdxType;
	ibb.mtlBuffer = vtxIdxBuff->_mtlBuffer;
	ibb.offset = vtxIdxBuff->_offset;
	ibb.size = vtxIdxBuff->_length;

	// Schedule a compute action to populate indexed buffers from non-indexed buffers.
	cmdEncoder->encodeStoreActions(true);
	id<MTLComputeCommandEncoder> mtlConvertEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
	MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
	id<MTLComputePipelineState> mtlConvertState = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectPopulateIndexesMTLComputePipelineState();
	state.bindPipeline(mtlConvertEncoder, mtlConvertState);
	state.bindBuffer(mtlConvertEncoder, indirectBuffer,              indirectBufferOffset,      0);
	state.bindBuffer(mtlConvertEncoder, indirectIdxBuff->_mtlBuffer, indirectIdxBuff->_offset, 1);
	state.bindStructBytes(mtlConvertEncoder, &indirectBufferStride,     2);
	state.bindStructBytes(mtlConvertEncoder, &_drawCount,               3);
	state.bindBuffer(mtlConvertEncoder, ibb.mtlBuffer, ibb.offset, 4);
	if (cmdEncoder->getMetalFeatures().nonUniformThreadgroups) {
		[mtlConvertEncoder dispatchThreads: MTLSizeMake(_drawCount, 1, 1)
					 threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
	} else {
		[mtlConvertEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_drawCount, mtlConvertState.threadExecutionWidth), 1, 1)
						  threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
	}
	// Switch back to rendering now.
	cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);

	MVKCmdDrawIndexedIndirect diiCmd;
	diiCmd.setContent(cmdEncoder->_cmdBuffer,
					  indirectIdxBuff->_mtlBuffer,
					  indirectIdxBuff->_offset,
					  _drawCount,
					  indirectIdxBuffStride);
	diiCmd.encode(cmdEncoder, ibb);
}

void MVKCmdDrawIndirect::encode(MVKCommandEncoder* cmdEncoder) {

	cmdEncoder->restartMetalRenderPassIfNeeded();
	id<MTLBuffer> indirectBuffer = _mtlIndirectBuffer;
	VkDeviceSize indirectBufferOffset = _mtlIndirectBufferOffset;
	uint32_t indirectBufferStride = _mtlIndirectBufferStride;

	if (_mtlCountBuffer && _drawCount > 0) {
		auto* convertedBuffer = encodeIndirectCountConversion(cmdEncoder,
				indirectBuffer,
				indirectBufferOffset,
				indirectBufferStride,
				_mtlCountBuffer,
				_mtlCountBufferOffset,
				_drawCount,
				false);
		indirectBuffer = convertedBuffer->_mtlBuffer;
		indirectBufferOffset = convertedBuffer->_offset;
		indirectBufferStride = sizeof(MTLDrawPrimitivesIndirectArguments);
	}

	auto* pipeline = cmdEncoder->getGraphicsPipeline();
	auto& mtlFeats = cmdEncoder->getMetalFeatures();
	auto& dvcLimits = cmdEncoder->getDeviceProperties().limits;
	// Metal doesn't support triangle fans, so encode it as indexed indirect triangles instead.
	if (pipeline->getVkPrimitiveTopology() == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN) {
		encodeIndexedIndirect(cmdEncoder, indirectBuffer, indirectBufferOffset, indirectBufferStride);
		return;
	}

	auto zeroDivisorBuffers = encodeIndirectZeroDivisorVertexBufferCopies(cmdEncoder,
			pipeline,
			indirectBuffer,
			indirectBufferOffset,
			indirectBufferStride,
			_drawCount,
			false);

    cmdEncoder->_isIndexedDraw = false;

    bool needsInstanceAdjustment = cmdEncoder->getSubpass()->isMultiview() &&
                                   cmdEncoder->getPhysicalDevice()->canUseInstancingForMultiview();
    // The indirect calls for dispatchThreadgroups:... and drawPatches:... have different formats.
    // We have to convert from the drawPrimitives:... format to them.
    // While we're at it, we can create the temporary output buffers once and reuse them
    // for each draw.
    const MVKMTLBufferAllocation* tempIndirectBuff = nullptr;
	const MVKMTLBufferAllocation* tcParamsBuff = nullptr;
    const MVKMTLBufferAllocation* vtxOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcPatchOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcLevelBuff = nullptr;
    const MVKMTLBufferAllocation* tempDrawIDBuff = nullptr;
    uint32_t patchCount = 0, vertexCount = 0;
    uint32_t inControlPointCount = 0, outControlPointCount = 0;
	VkDeviceSize paramsIncr = 0;

    id<MTLBuffer> mtlIndBuff = indirectBuffer;
    VkDeviceSize mtlIndBuffOfst = indirectBufferOffset;
    VkDeviceSize mtlParmBuffOfst = 0;
    NSUInteger vtxThreadExecWidth = 0;
    NSUInteger tcWorkgroupSize = 0;

    if (pipeline->isTessellationPipeline()) {
        // We can't read the indirect buffer CPU-side, since it may change between
        // encoding and execution. So we don't know how big to make the buffers.
        // We must assume an arbitrarily large number of vertices may be submitted.
        // But not too many, or we'll exhaust available VRAM.
        inControlPointCount = cmdEncoder->getVkGraphics().getPatchControlPoints();
        outControlPointCount = pipeline->getOutputControlPointCount();
        vertexCount = kMVKMaxDrawIndirectVertexCount;
        patchCount = mvkCeilingDivide(vertexCount, inControlPointCount);
        VkDeviceSize indirectSize = (2 * sizeof(MTLDispatchThreadgroupsIndirectArguments) + sizeof(MTLDrawPatchIndirectArguments) + sizeof(MTLStageInRegionIndirectArguments)) * _drawCount;
		paramsIncr = std::max((size_t)dvcLimits.minUniformBufferOffsetAlignment, sizeof(uint32_t) * 2);
		VkDeviceSize paramsSize = paramsIncr * _drawCount;
        tempIndirectBuff = cmdEncoder->getTempMTLBuffer(indirectSize, true);
        mtlIndBuff = tempIndirectBuff->_mtlBuffer;
        mtlIndBuffOfst = tempIndirectBuff->_offset;
		tcParamsBuff = cmdEncoder->getTempMTLBuffer(paramsSize, true);
        mtlParmBuffOfst = tcParamsBuff->_offset;
        if (pipeline->needsVertexOutputBuffer()) {
            vtxOutBuff = cmdEncoder->getTempMTLBuffer(vertexCount * 4 * dvcLimits.maxVertexOutputComponents, true);
        }
        if (pipeline->needsTessCtlOutputBuffer()) {
            tcOutBuff = cmdEncoder->getTempMTLBuffer(outControlPointCount * patchCount * 4 * dvcLimits.maxTessellationControlPerVertexOutputComponents, true);
        }
        if (pipeline->needsTessCtlPatchOutputBuffer()) {
            tcPatchOutBuff = cmdEncoder->getTempMTLBuffer(patchCount * 4 * dvcLimits.maxTessellationControlPerPatchOutputComponents, true);
        }
        tcLevelBuff = cmdEncoder->getTempMTLBuffer(patchCount * sizeof(MTLQuadTessellationFactorsHalf), true);

        vtxThreadExecWidth = pipeline->getTessVertexStageState().threadExecutionWidth;
        NSUInteger sgSize = pipeline->getTessControlStageState().threadExecutionWidth;
        tcWorkgroupSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
        while (tcWorkgroupSize > dvcLimits.maxComputeWorkGroupSize[0]) {
            sgSize >>= 1;
            tcWorkgroupSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
        }
    } else if (needsInstanceAdjustment) {
        // In this case, we need to adjust the instance count for the views being drawn.
        VkDeviceSize indirectSize = sizeof(MTLDrawPrimitivesIndirectArguments) * _drawCount;
        tempIndirectBuff = cmdEncoder->getTempMTLBuffer(indirectSize, true);
        mtlIndBuff = tempIndirectBuff->_mtlBuffer;
        mtlIndBuffOfst = tempIndirectBuff->_offset;
    }

	MVKPiplineStages stages;
    pipeline->getStages(stages);

    if (pipeline->needsDrawIdBuffer()) {
        tempDrawIDBuff = cmdEncoder->getTempMTLBuffer(_drawCount * sizeof(uint32_t));

        auto* drawIDs = (uint32_t*)((char*)[tempDrawIDBuff->_mtlBuffer contents] + tempDrawIDBuff->_offset);
        for (uint32_t i = 0; i < _drawCount; i++) {
            drawIDs[i] = i;
        }
    }
    for (uint32_t drawIdx = 0; drawIdx < _drawCount; drawIdx++) {
        for (uint32_t s : stages) {
            auto stage = MVKGraphicsStage(s);
            id<MTLComputeCommandEncoder> mtlTessCtlEncoder = nil;
            if (drawIdx == 0 && stage == kMVKGraphicsStageVertex && pipeline->isTessellationPipeline()) {
                // We need the indirect buffers now. This must be done before finalizing
                // draw state, or the pipeline will get overridden. This is a good time
                // to do it, since it will require switching to compute anyway. Do it all
                // at once to get it over with.
				cmdEncoder->encodeStoreActions(true);
				mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
				id<MTLComputePipelineState> mtlConvertState = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectTessConvertBuffersMTLComputePipelineState(false);
				MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
				state.bindPipeline(mtlTessCtlEncoder, mtlConvertState);
				state.bindBuffer(mtlTessCtlEncoder, indirectBuffer,                indirectBufferOffset,      0);
				state.bindBuffer(mtlTessCtlEncoder, tempIndirectBuff->_mtlBuffer, tempIndirectBuff->_offset, 1);
				state.bindBuffer(mtlTessCtlEncoder, tcParamsBuff->_mtlBuffer,     tcParamsBuff->_offset,     2);
				state.bindStructBytes(mtlTessCtlEncoder, &indirectBufferStride,     3);
				state.bindStructBytes(mtlTessCtlEncoder, &inControlPointCount,      4);
				state.bindStructBytes(mtlTessCtlEncoder, &outControlPointCount,     5);
				state.bindStructBytes(mtlTessCtlEncoder, &_drawCount,               6);
				state.bindStructBytes(mtlTessCtlEncoder, &vtxThreadExecWidth,       7);
				state.bindStructBytes(mtlTessCtlEncoder, &tcWorkgroupSize,          8);
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlTessCtlEncoder dispatchThreads: MTLSizeMake(_drawCount, 1, 1)
								 threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
				} else {
					[mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_drawCount, mtlConvertState.threadExecutionWidth), 1, 1)
									  threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
				}
            } else if (drawIdx == 0 && needsInstanceAdjustment) {
                // Similarly, for multiview, we need to adjust the instance count now.
                // Unfortunately, this requires switching to compute.
                // TODO: Consider using tile shaders to avoid this cost.
				cmdEncoder->encodeStoreActions(true);
				id<MTLComputeCommandEncoder> mtlConvertEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
				id<MTLComputePipelineState> mtlConvertState = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectConvertBuffersMTLComputePipelineState(false);
				uint32_t viewCount = cmdEncoder->getSubpass()->getViewCountInMetalPass(cmdEncoder->getMultiviewPassIndex());
				MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
				state.bindPipeline(mtlConvertEncoder, mtlConvertState);
				state.bindBuffer(mtlConvertEncoder, indirectBuffer,                indirectBufferOffset,      0);
				state.bindBuffer(mtlConvertEncoder, tempIndirectBuff->_mtlBuffer, tempIndirectBuff->_offset, 1);
				state.bindStructBytes(mtlConvertEncoder, &indirectBufferStride,     2);
				state.bindStructBytes(mtlConvertEncoder, &_drawCount,               3);
				state.bindStructBytes(mtlConvertEncoder, &viewCount,                4);
                if (mtlFeats.nonUniformThreadgroups) {
					[mtlConvertEncoder dispatchThreads: MTLSizeMake(_drawCount, 1, 1)
					             threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
                } else {
                    [mtlConvertEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_drawCount, mtlConvertState.threadExecutionWidth), 1, 1)
                                      threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
                }
                // Switch back to rendering now, since we don't have compute stages to run anyway.
                cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
            }

            if (drawIdx == 0 || pipeline->isTessellationPipeline() || needsInstanceAdjustment) {
                cmdEncoder->finalizeDrawState(stage);	// Ensure all updated state has been submitted to Metal
            }

			if ( !pipeline->hasValidMTLPipelineStates() ) { return; }	// Abort if this pipeline stage could not be compiled.

            switch (stage) {
                case kMVKGraphicsStageVertex:
                    mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
					bindIndirectZeroDivisorVertexBuffers(cmdEncoder, stage, zeroDivisorBuffers, drawIdx);
                    if (pipeline->needsVertexOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                              offset: vtxOutBuff->_offset
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Output]];
                    }
                    if (pipeline->needsDrawIdBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tempDrawIDBuff->_mtlBuffer
                                              offset: tempDrawIDBuff->_offset + drawIdx * sizeof(uint32_t)
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                    }
					// We must assume we can read up to the maximum number of vertices.
					[mtlTessCtlEncoder setStageInRegion: MTLRegionMake2D(0, 0, vertexCount, vertexCount)];
					[mtlTessCtlEncoder setStageInRegionWithIndirectBuffer: mtlIndBuff
						                             indirectBufferOffset: mtlIndBuffOfst];
					mtlIndBuffOfst += sizeof(MTLStageInRegionIndirectArguments);
					[mtlTessCtlEncoder dispatchThreadgroupsWithIndirectBuffer: mtlIndBuff
														 indirectBufferOffset: mtlIndBuffOfst
														threadsPerThreadgroup: MTLSizeMake(vtxThreadExecWidth, 1, 1)];
					mtlIndBuffOfst += sizeof(MTLDispatchThreadgroupsIndirectArguments);
                    break;
                case kMVKGraphicsStageTessControl:
                    mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                    if (pipeline->needsTessCtlOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tcOutBuff->_mtlBuffer
                                              offset: tcOutBuff->_offset
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::Output]];
                    }
                    if (pipeline->needsTessCtlPatchOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tcPatchOutBuff->_mtlBuffer
                                              offset: tcPatchOutBuff->_offset
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::PatchOutput]];
                    }
                    [mtlTessCtlEncoder setBuffer: tcLevelBuff->_mtlBuffer
                                          offset: tcLevelBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::TessLevel]];
					[mtlTessCtlEncoder setBuffer: tcParamsBuff->_mtlBuffer
										  offset: mtlParmBuffOfst
										 atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::IndirectParams]];
					mtlParmBuffOfst += paramsIncr;
                    if (pipeline->needsVertexOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                              offset: vtxOutBuff->_offset
                                             atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessCtlInputBufferBinding)];
                    }
                    [mtlTessCtlEncoder dispatchThreadgroupsWithIndirectBuffer: mtlIndBuff
                                                         indirectBufferOffset: mtlIndBuffOfst
                                                        threadsPerThreadgroup: MTLSizeMake(tcWorkgroupSize, 1, 1)];
                    mtlIndBuffOfst += sizeof(MTLDispatchThreadgroupsIndirectArguments);
                    // Running this stage prematurely ended the render pass, so we have to start it up again.
                    // TODO: On iOS, maybe we could use a tile shader to avoid this.
                    cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
                    break;
                case kMVKGraphicsStageRasterization:
					bindIndirectZeroDivisorVertexBuffers(cmdEncoder, stage, zeroDivisorBuffers, drawIdx);
                    if (pipeline->isTessellationPipeline()) {
						if (mtlFeats.indirectTessellationDrawing) {
							if (pipeline->needsTessCtlOutputBuffer()) {
								[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcOutBuff->_mtlBuffer
																		offset: tcOutBuff->_offset
																	   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalInputBufferBinding)];
							}
							if (pipeline->needsTessCtlPatchOutputBuffer()) {
								[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcPatchOutBuff->_mtlBuffer
																		offset: tcPatchOutBuff->_offset
																	   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalPatchInputBufferBinding)];
							}
							[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcLevelBuff->_mtlBuffer
																	offset: tcLevelBuff->_offset
																   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalLevelBufferBinding)];
							[cmdEncoder->_mtlRenderEncoder setTessellationFactorBuffer: tcLevelBuff->_mtlBuffer
																				offset: tcLevelBuff->_offset
																		instanceStride: 0];
							[cmdEncoder->_mtlRenderEncoder drawPatches: outControlPointCount
													  patchIndexBuffer: nil
												patchIndexBufferOffset: 0
														indirectBuffer: mtlIndBuff
												  indirectBufferOffset: mtlIndBuffOfst];
						}

						mtlIndBuffOfst += sizeof(MTLDrawPatchIndirectArguments);
                    } else {
                        if (pipeline->needsDrawIdBuffer()) {
                            [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tempDrawIDBuff->_mtlBuffer
                                                                    offset: tempDrawIDBuff->_offset + drawIdx * sizeof(uint32_t)
                                                                   atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                        }
                        [cmdEncoder->_mtlRenderEncoder drawPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                       indirectBuffer: mtlIndBuff
                                                 indirectBufferOffset: mtlIndBuffOfst];
                        mtlIndBuffOfst += needsInstanceAdjustment ? sizeof(MTLDrawPrimitivesIndirectArguments) : indirectBufferStride;
                    }
                    break;
            }
        }
    }
}


#pragma mark -
#pragma mark MVKCmdDrawIndexedIndirect

typedef struct MVKVertexAdjustments {
	uint8_t mtlIndexType = MTLIndexTypeUInt16;	// Enum must match enum in shader
	bool isMultiView = false;
	bool isTriangleFan = false;
	bool isPrimRestart = true;
	bool isUint8Index = false;
	bool isProvokingVertexLast = false;

	bool needsAdjustment() { return isMultiView || isTriangleFan; }
} MVKVertexAdjustments;

VkResult MVKCmdDrawIndexedIndirect::setContent(MVKCommandBuffer* cmdBuff,
											   VkBuffer buffer,
											   VkDeviceSize offset,
											   uint32_t drawCount,
											   uint32_t stride) {
	auto* mvkBuff = (MVKBuffer*)buffer;
	return setContent(cmdBuff,
					  mvkBuff->getMTLBuffer(),
					  mvkBuff->getMTLBufferOffset() + offset,
					  drawCount,
					  stride);
}

VkResult MVKCmdDrawIndexedIndirect::setContent(MVKCommandBuffer* cmdBuff,
										   id<MTLBuffer> indirectMTLBuff,
										   VkDeviceSize indirectMTLBuffOffset,
										   uint32_t drawCount,
										   uint32_t stride) {
	_mtlIndirectBuffer = indirectMTLBuff;
	_mtlIndirectBufferOffset = indirectMTLBuffOffset;
	_mtlIndirectBufferStride = stride;
	_drawCount = drawCount;
	_mtlCountBuffer = nil;
	_mtlCountBufferOffset = 0;

	// Validate
	auto& mtlFeats = cmdBuff->getMetalFeatures();
	if ( !mtlFeats.indirectDrawing ) {
		return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndexedIndirect(): The current device does not support indirect drawing.");
	}
	if (cmdBuff->_lastTessellationPipeline && !mtlFeats.indirectTessellationDrawing) {
		return cmdBuff->reportError(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdDrawIndexedIndirect(): The current device does not support indirect tessellated drawing.");
	}

	return VK_SUCCESS;
}

VkResult MVKCmdDrawIndexedIndirect::setContent(MVKCommandBuffer* cmdBuff,
													   VkBuffer buffer,
													   VkDeviceSize offset,
													   VkBuffer countBuffer,
													   VkDeviceSize countBufferOffset,
													   uint32_t maxDrawCount,
													   uint32_t stride) {
	VkResult result = setContent(cmdBuff, buffer, offset, maxDrawCount, stride);
	if (result != VK_SUCCESS) {
		return result;
	}
	MVKBuffer* mvkCountBuffer = (MVKBuffer*)countBuffer;
	_mtlCountBuffer = mvkCountBuffer->getMTLBuffer();
	_mtlCountBufferOffset = mvkCountBuffer->getMTLBufferOffset() + countBufferOffset;
	return VK_SUCCESS;
}

void MVKCmdDrawIndexedIndirect::encode(MVKCommandEncoder* cmdEncoder) {
	cmdEncoder->restartMetalRenderPassIfNeeded();
	encode(cmdEncoder, cmdEncoder->getVkGraphics()._indexBuffer);
}

void MVKCmdDrawIndexedIndirect::encode(MVKCommandEncoder* cmdEncoder, const MVKIndexMTLBufferBinding& ibbOrig) {

	id<MTLBuffer> indirectBuffer = _mtlIndirectBuffer;
	VkDeviceSize indirectBufferOffset = _mtlIndirectBufferOffset;
	uint32_t indirectBufferStride = _mtlIndirectBufferStride;
	if (_mtlCountBuffer && _drawCount > 0) {
		auto* convertedBuffer = encodeIndirectCountConversion(cmdEncoder,
				indirectBuffer,
				indirectBufferOffset,
				indirectBufferStride,
				_mtlCountBuffer,
				_mtlCountBufferOffset,
				_drawCount,
				true);
		indirectBuffer = convertedBuffer->_mtlBuffer;
		indirectBufferOffset = convertedBuffer->_offset;
		indirectBufferStride = sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
	}

    cmdEncoder->_isIndexedDraw = true;

    MVKIndexMTLBufferBinding ibb = ibbOrig;
    if (ibb.vkIndexType == VK_INDEX_TYPE_UINT8) {
        auto* converted = convertUint8IndexBuffer(cmdEncoder, ibb);
        ibb.mtlBuffer = converted->_mtlBuffer;
        ibb.offset = converted->_offset;
    }

	MVKIndexMTLBufferBinding ibbTriFan = ibb;
	auto* pipeline = cmdEncoder->getGraphicsPipeline();
	auto& mtlFeats = cmdEncoder->getMetalFeatures();
	auto& dvcLimits = cmdEncoder->getDeviceProperties().limits;
	auto zeroDivisorBuffers = encodeIndirectZeroDivisorVertexBufferCopies(cmdEncoder,
			pipeline,
			indirectBuffer,
			indirectBufferOffset,
			indirectBufferStride,
			_drawCount,
			true);

	MVKVertexAdjustments vtxAdjmts{};
	vtxAdjmts.mtlIndexType = ibb.mtlIndexType;
	vtxAdjmts.isMultiView = (cmdEncoder->getSubpass()->isMultiview() &&
							 cmdEncoder->getPhysicalDevice()->canUseInstancingForMultiview());
	vtxAdjmts.isTriangleFan = pipeline->getVkPrimitiveTopology() == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN;
#if MVK_USE_METAL_PRIVATE_API
	// With private APIs for primitive restart, we need to handle disabled restart and raw Uint8 indices.
	vtxAdjmts.isPrimRestart = cmdEncoder->getState().vkGraphics().isPrimitiveRestartEnabled();
	vtxAdjmts.isUint8Index = ibb.vkIndexType == VK_INDEX_TYPE_UINT8;
	vtxAdjmts.isProvokingVertexLast = cmdEncoder->getState().vkGraphics().getProvokingVertexMode() == MTLProvokingVertexModeLast;
#endif

	// The indirect calls for dispatchThreadgroups:... and drawPatches:... have different formats.
    // We have to convert from the drawIndexedPrimitives:... format to them.
    // While we're at it, we can create the temporary output buffers once and reuse them
    // for each draw.
    const MVKMTLBufferAllocation* tempIndirectBuff = nullptr;
    const MVKMTLBufferAllocation* tcParamsBuff = nullptr;
    const MVKMTLBufferAllocation* vtxOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcPatchOutBuff = nullptr;
    const MVKMTLBufferAllocation* tcLevelBuff = nullptr;
    const MVKMTLBufferAllocation* vtxIndexBuff = nullptr;
    const MVKMTLBufferAllocation* tempDrawIDBuff = nullptr;
    uint32_t patchCount = 0, vertexCount = 0;
    uint32_t inControlPointCount = 0, outControlPointCount = 0;
	VkDeviceSize paramsIncr = 0;

	id<MTLBuffer> mtlIndBuff = indirectBuffer;
    VkDeviceSize mtlIndBuffOfst = indirectBufferOffset;
    VkDeviceSize mtlTempIndBuffOfst = indirectBufferOffset;
    VkDeviceSize mtlParmBuffOfst = 0;
    NSUInteger vtxThreadExecWidth = 0;
    NSUInteger tcWorkgroupSize = 0;

    if (pipeline->isTessellationPipeline()) {
        // We can't read the indirect buffer CPU-side, since it may change between
        // encoding and execution. So we don't know how big to make the buffers.
        // We must assume an arbitrarily large number of vertices may be submitted.
        // But not too many, or we'll exhaust available VRAM.
        inControlPointCount = cmdEncoder->getVkGraphics().getPatchControlPoints();
        outControlPointCount = pipeline->getOutputControlPointCount();
        vertexCount = kMVKMaxDrawIndirectVertexCount;
        patchCount = mvkCeilingDivide(vertexCount, inControlPointCount);
        VkDeviceSize indirectSize = (sizeof(MTLDispatchThreadgroupsIndirectArguments) + sizeof(MTLDrawPatchIndirectArguments) + sizeof(MTLStageInRegionIndirectArguments)) * _drawCount;
		paramsIncr = std::max((size_t)dvcLimits.minUniformBufferOffsetAlignment, sizeof(uint32_t) * 2);
		VkDeviceSize paramsSize = paramsIncr * _drawCount;
        tempIndirectBuff = cmdEncoder->getTempMTLBuffer(indirectSize, true);
        mtlIndBuff = tempIndirectBuff->_mtlBuffer;
        mtlTempIndBuffOfst = tempIndirectBuff->_offset;
        tcParamsBuff = cmdEncoder->getTempMTLBuffer(paramsSize, true);
        mtlParmBuffOfst = tcParamsBuff->_offset;
        if (pipeline->needsVertexOutputBuffer()) {
            vtxOutBuff = cmdEncoder->getTempMTLBuffer(vertexCount * 4 * dvcLimits.maxVertexOutputComponents, true);
        }
        if (pipeline->needsTessCtlOutputBuffer()) {
            tcOutBuff = cmdEncoder->getTempMTLBuffer(outControlPointCount * patchCount * 4 * dvcLimits.maxTessellationControlPerVertexOutputComponents, true);
        }
        if (pipeline->needsTessCtlPatchOutputBuffer()) {
            tcPatchOutBuff = cmdEncoder->getTempMTLBuffer(patchCount * 4 * dvcLimits.maxTessellationControlPerPatchOutputComponents, true);
        }
        tcLevelBuff = cmdEncoder->getTempMTLBuffer(patchCount * sizeof(MTLQuadTessellationFactorsHalf), true);
        vtxIndexBuff = cmdEncoder->getTempMTLBuffer(ibb.size, true);

        id<MTLComputePipelineState> vtxState;
        vtxState = ibb.mtlIndexType == MTLIndexTypeUInt16 ? pipeline->getTessVertexStageIndex16State() : pipeline->getTessVertexStageIndex32State();
        vtxThreadExecWidth = vtxState.threadExecutionWidth;

        NSUInteger sgSize = pipeline->getTessControlStageState().threadExecutionWidth;
        tcWorkgroupSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
        while (tcWorkgroupSize > dvcLimits.maxComputeWorkGroupSize[0]) {
            sgSize >>= 1;
            tcWorkgroupSize = mvkLeastCommonMultiple(outControlPointCount, sgSize);
        }
    } else if (vtxAdjmts.needsAdjustment()) {
        // In this case, we need to adjust the instance count for the views being drawn.
        VkDeviceSize indirectSize = sizeof(MTLDrawIndexedPrimitivesIndirectArguments) * _drawCount;
        tempIndirectBuff = cmdEncoder->getTempMTLBuffer(indirectSize, true);
        mtlIndBuff = tempIndirectBuff->_mtlBuffer;
        mtlTempIndBuffOfst = tempIndirectBuff->_offset;
		if (vtxAdjmts.isTriangleFan) {
			auto* triVtxBuff = cmdEncoder->getTempMTLBuffer(mvkMTLIndexTypeSizeInBytes((MTLIndexType)ibb.mtlIndexType) * kMVKMaxDrawIndirectVertexCount, true);
			ibb.mtlBuffer = triVtxBuff->_mtlBuffer;
			ibb.offset = triVtxBuff->_offset;
		}
    }

	MVKPiplineStages stages;
    pipeline->getStages(stages);

    if (pipeline->needsDrawIdBuffer()) {
        tempDrawIDBuff = cmdEncoder->getTempMTLBuffer(_drawCount * sizeof(uint32_t));

        auto* drawIDs = (uint32_t*)((char*)[tempDrawIDBuff->_mtlBuffer contents] + tempDrawIDBuff->_offset);
        for (uint32_t i = 0; i < _drawCount; i++) {
            drawIDs[i] = i;
        }
    }
    for (uint32_t drawIdx = 0; drawIdx < _drawCount; drawIdx++) {
        for (uint32_t s : stages) {
            auto stage = MVKGraphicsStage(s);
            id<MTLComputeCommandEncoder> mtlTessCtlEncoder = nil;
            if (stage == kMVKGraphicsStageVertex && pipeline->isTessellationPipeline()) {
				cmdEncoder->encodeStoreActions(true);
				MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
                mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                // We need the indirect buffers now. This must be done before finalizing
                // draw state, or the pipeline will get overridden. This is a good time
                // to do it, since it will require switching to compute anyway. Do it all
                // at once to get it over with.
                if (drawIdx == 0) {
                    id<MTLComputePipelineState> mtlConvertState = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectTessConvertBuffersMTLComputePipelineState(true);
                    state.bindPipeline(mtlTessCtlEncoder, mtlConvertState);
                    state.bindBuffer(mtlTessCtlEncoder, indirectBuffer,                indirectBufferOffset,      0);
                    state.bindBuffer(mtlTessCtlEncoder, tempIndirectBuff->_mtlBuffer, tempIndirectBuff->_offset, 1);
                    state.bindBuffer(mtlTessCtlEncoder, tcParamsBuff->_mtlBuffer,     tcParamsBuff->_offset,     2);
                    state.bindStructBytes(mtlTessCtlEncoder, &indirectBufferStride,     3);
                    state.bindStructBytes(mtlTessCtlEncoder, &inControlPointCount,      4);
                    state.bindStructBytes(mtlTessCtlEncoder, &outControlPointCount,     5);
                    state.bindStructBytes(mtlTessCtlEncoder, &_drawCount,               6);
                    state.bindStructBytes(mtlTessCtlEncoder, &vtxThreadExecWidth,       7);
                    state.bindStructBytes(mtlTessCtlEncoder, &tcWorkgroupSize,          8);
                    [mtlTessCtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_drawCount, mtlConvertState.threadExecutionWidth), 1, 1)
                                      threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
                }
                // We actually need to make a copy of the index buffer, because there's no way to tell Metal to
                // offset an index buffer from a value in an indirect buffer. This also
                // means that, to make a copy, we have to use a compute shader.
                state.bindPipeline(mtlTessCtlEncoder, cmdEncoder->getCommandEncodingPool()->getCmdDrawIndexedCopyIndexBufferMTLComputePipelineState((MTLIndexType)ibb.mtlIndexType));
                state.bindBuffer(mtlTessCtlEncoder, ibb.mtlBuffer,            ibb.offset,            0);
                state.bindBuffer(mtlTessCtlEncoder, vtxIndexBuff->_mtlBuffer, vtxIndexBuff->_offset, 1);
                state.bindBuffer(mtlTessCtlEncoder, indirectBuffer,            mtlIndBuffOfst,        2);
                [mtlTessCtlEncoder dispatchThreadgroupsWithIndirectBuffer: mtlIndBuff
													 indirectBufferOffset: mtlTempIndBuffOfst + sizeof(MTLStageInRegionIndirectArguments)
                                                    threadsPerThreadgroup: MTLSizeMake(vtxThreadExecWidth, 1, 1)];
				mtlIndBuffOfst += sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
            } else if (drawIdx == 0 && vtxAdjmts.needsAdjustment()) {
                // Similarly, for multiview, we need to adjust the instance count now.
                // Unfortunately, this requires switching to compute. Luckily, we don't also
                // have to copy the index buffer.
                // TODO: Consider using tile shaders to avoid this cost.
				cmdEncoder->encodeStoreActions(true);
				MVKMetalComputeCommandEncoderState& state = cmdEncoder->getMtlCompute();
				id<MTLComputeCommandEncoder> mtlConvertEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
				id<MTLComputePipelineState> mtlConvertState = cmdEncoder->getCommandEncodingPool()->getCmdDrawIndirectConvertBuffersMTLComputePipelineState(true);
				uint32_t viewCount = cmdEncoder->getSubpass()->getViewCountInMetalPass(cmdEncoder->getMultiviewPassIndex());
				state.bindPipeline(mtlConvertEncoder, mtlConvertState);
				state.bindBuffer(mtlConvertEncoder, indirectBuffer,                indirectBufferOffset,      0);
				state.bindBuffer(mtlConvertEncoder, tempIndirectBuff->_mtlBuffer, tempIndirectBuff->_offset, 1);
				state.bindStructBytes(mtlConvertEncoder, &indirectBufferStride,     2);
				state.bindStructBytes(mtlConvertEncoder, &_drawCount,               3);
				state.bindStructBytes(mtlConvertEncoder, &viewCount,                4);
				state.bindStructBytes(mtlConvertEncoder, &vtxAdjmts,                5);
				state.bindBuffer(mtlConvertEncoder, ibb.mtlBuffer,       ibb.offset,       6);
				state.bindBuffer(mtlConvertEncoder, ibbTriFan.mtlBuffer, ibbTriFan.offset, 7);
				if (mtlFeats.nonUniformThreadgroups) {
					[mtlConvertEncoder dispatchThreads: MTLSizeMake(_drawCount, 1, 1)
								 threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
				} else {
					[mtlConvertEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_drawCount, mtlConvertState.threadExecutionWidth), 1, 1)
									  threadsPerThreadgroup: MTLSizeMake(mtlConvertState.threadExecutionWidth, 1, 1)];
				}
				// Switch back to rendering now, since we don't have compute stages to run anyway.
                cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
            }

			if (drawIdx == 0 || pipeline->isTessellationPipeline() || vtxAdjmts.needsAdjustment()) {
				cmdEncoder->finalizeDrawState(stage);	// Ensure all updated state has been submitted to Metal
			}
			if ( !pipeline->hasValidMTLPipelineStates() ) { return; }	// Abort if this pipeline stage could not be compiled.

            switch (stage) {
                case kMVKGraphicsStageVertex:
                    mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                    if (pipeline->needsVertexOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                             offset: vtxOutBuff->_offset
                                            atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Output]];
                    }
                    if (pipeline->needsDrawIdBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tempDrawIDBuff->_mtlBuffer
                                              offset: tempDrawIDBuff->_offset + drawIdx * sizeof(uint32_t)
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                    }
					[mtlTessCtlEncoder setBuffer: vtxIndexBuff->_mtlBuffer
										  offset: vtxIndexBuff->_offset
										 atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::Index]];
					[mtlTessCtlEncoder setStageInRegion: MTLRegionMake2D(0, 0, vertexCount, vertexCount)];
					[mtlTessCtlEncoder setStageInRegionWithIndirectBuffer: mtlIndBuff
						                             indirectBufferOffset: mtlTempIndBuffOfst];
					mtlTempIndBuffOfst += sizeof(MTLStageInRegionIndirectArguments);
					// Bind the copied zero-divisor vertex data for this indirect command.
					bindIndirectZeroDivisorVertexBuffers(cmdEncoder, stage, zeroDivisorBuffers, drawIdx);
					[mtlTessCtlEncoder dispatchThreadgroupsWithIndirectBuffer: mtlIndBuff
														 indirectBufferOffset: mtlTempIndBuffOfst
														threadsPerThreadgroup: MTLSizeMake(vtxThreadExecWidth, 1, 1)];
					mtlTempIndBuffOfst += sizeof(MTLDispatchThreadgroupsIndirectArguments);
                    break;
                case kMVKGraphicsStageTessControl:
                    mtlTessCtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseTessellationVertexTessCtl);
                    if (pipeline->needsTessCtlOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tcOutBuff->_mtlBuffer
                                              offset: tcOutBuff->_offset
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::Output]];
                    }
                    if (pipeline->needsTessCtlPatchOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: tcPatchOutBuff->_mtlBuffer
                                              offset: tcPatchOutBuff->_offset
                                             atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::PatchOutput]];
                    }
                    [mtlTessCtlEncoder setBuffer: tcLevelBuff->_mtlBuffer
                                          offset: tcLevelBuff->_offset
                                         atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::TessLevel]];
					[mtlTessCtlEncoder setBuffer: tcParamsBuff->_mtlBuffer
										  offset: mtlParmBuffOfst
										 atIndex: pipeline->getImplicitBuffers(kMVKShaderStageTessCtl).ids[MVKImplicitBuffer::IndirectParams]];
					mtlParmBuffOfst += paramsIncr;
                    if (pipeline->needsVertexOutputBuffer()) {
                        [mtlTessCtlEncoder setBuffer: vtxOutBuff->_mtlBuffer
                                              offset: vtxOutBuff->_offset
                                             atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessCtlInputBufferBinding)];
                    }
                    [mtlTessCtlEncoder dispatchThreadgroupsWithIndirectBuffer: mtlIndBuff
                                                         indirectBufferOffset: mtlTempIndBuffOfst
                                                        threadsPerThreadgroup: MTLSizeMake(tcWorkgroupSize, 1, 1)];
                    mtlTempIndBuffOfst += sizeof(MTLDispatchThreadgroupsIndirectArguments);
                    // Running this stage prematurely ended the render pass, so we have to start it up again.
                    // TODO: On iOS, maybe we could use a tile shader to avoid this.
                    cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass);
                    break;
                case kMVKGraphicsStageRasterization:
                    if (pipeline->isTessellationPipeline()) {
						if (mtlFeats.indirectTessellationDrawing) {
							if (pipeline->needsTessCtlOutputBuffer()) {
								[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcOutBuff->_mtlBuffer
																		offset: tcOutBuff->_offset
																	   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalInputBufferBinding)];
							}
							if (pipeline->needsTessCtlPatchOutputBuffer()) {
								[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcPatchOutBuff->_mtlBuffer
																		offset: tcPatchOutBuff->_offset
																	   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalPatchInputBufferBinding)];
							}
							[cmdEncoder->_mtlRenderEncoder setVertexBuffer: tcLevelBuff->_mtlBuffer
																	offset: tcLevelBuff->_offset
																   atIndex: cmdEncoder->getDevice()->getMetalBufferIndexForVertexAttributeBinding(kMVKTessEvalLevelBufferBinding)];
							[cmdEncoder->_mtlRenderEncoder setTessellationFactorBuffer: tcLevelBuff->_mtlBuffer
																				offset: tcLevelBuff->_offset
																		instanceStride: 0];
							[cmdEncoder->_mtlRenderEncoder drawPatches: outControlPointCount
							                          patchIndexBuffer: nil
							                    patchIndexBufferOffset: 0
							                            indirectBuffer: mtlIndBuff
							                      indirectBufferOffset: mtlTempIndBuffOfst];
						}

						mtlTempIndBuffOfst += sizeof(MTLDrawPatchIndirectArguments);
                    } else {
						bindIndirectZeroDivisorVertexBuffers(cmdEncoder, stage, zeroDivisorBuffers, drawIdx);
                        if (pipeline->needsDrawIdBuffer()) {
                            [cmdEncoder->_mtlRenderEncoder setVertexBuffer: tempDrawIDBuff->_mtlBuffer
                                                                    offset: tempDrawIDBuff->_offset + drawIdx * sizeof(uint32_t)
                                                                   atIndex: pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId]];
                        }
                        [cmdEncoder->_mtlRenderEncoder drawIndexedPrimitives: cmdEncoder->getMtlGraphics().getPrimitiveType()
                                                                   indexType: (MTLIndexType)ibb.mtlIndexType
                                                                 indexBuffer: ibb.mtlBuffer
                                                           indexBufferOffset: ibb.offset
                                                              indirectBuffer: mtlIndBuff
                                                        indirectBufferOffset: mtlTempIndBuffOfst];
                        mtlTempIndBuffOfst += vtxAdjmts.needsAdjustment() ? sizeof(MTLDrawIndexedPrimitivesIndirectArguments) : indirectBufferStride;
                    }
                    break;
            }
        }
    }
}


#pragma mark -
#pragma mark MVKCmdExecuteGeneratedCommands

VkResult MVKCmdExecuteGeneratedCommands::setContent(MVKCommandBuffer* cmdBuff,
													VkBool32 isPreprocessed,
													const VkGeneratedCommandsInfoEXT* pInfo) {
	MVKDevice* mvkDev = cmdBuff->getDevice();
	_layout = (MVKIndirectCommandsLayout*)pInfo->indirectCommandsLayout;
	_maxSequenceCount = pInfo->maxSequenceCount;
	VkDeviceSize offset = 0;
	MVKBuffer* stream = mvkDev->getBufferAtAddress(pInfo->indirectAddress, offset);
	if ( !stream ) {
		return cmdBuff->reportError(VK_ERROR_INITIALIZATION_FAILED, "vkCmdExecuteGeneratedCommandsEXT(): No buffer at the indirect address.");
	}
	_mtlStream = stream->getMTLBuffer();
	_mtlStreamOffset = stream->getMTLBufferOffset() + offset;
	_mtlCount = nil;
	_mtlCountOffset = 0;
	if (pInfo->sequenceCountAddress) {
		MVKBuffer* count = mvkDev->getBufferAtAddress(pInfo->sequenceCountAddress, offset, sizeof(uint32_t));
		if ( !count ) {
			return cmdBuff->reportError(VK_ERROR_INITIALIZATION_FAILED, "vkCmdExecuteGeneratedCommandsEXT(): No buffer at the sequence count address.");
		}
		_mtlCount = count->getMTLBuffer();
		_mtlCountOffset = count->getMTLBufferOffset() + offset;
	}
	return VK_SUCCESS;
}

// Forwards everything to a render encoder, recording the vertex and fragment buffers bound (bytes are copied to
// temporary buffers), for the draws of generated commands from an indirect command buffer, which bind every buffer.
struct MVKDGCCapturedBuffer {
	id<MTLBuffer> buffer;
	NSUInteger offset;
	NSUInteger stride;
	bool hasStride;
};

@interface MVKDGCBindingCapture : NSProxy {
@public
	id<MTLRenderCommandEncoder> _target;
	MVKCommandEncoder* _cmdEncoder;
	MVKDGCCapturedBuffer _vertex[kMVKMaxBufferCount];
	MVKDGCCapturedBuffer _fragment[kMVKMaxBufferCount];
	uint32_t _vertexMask;
	uint32_t _fragmentMask;
}
@end

@implementation MVKDGCBindingCapture

static void mvkDGCCapture(MVKDGCCapturedBuffer* buffers, uint32_t& mask, NSUInteger index,
						  id<MTLBuffer> buffer, NSUInteger offset, NSUInteger stride, bool hasStride) {
	if (index >= kMVKMaxBufferCount) { return; }
	if (buffer) {
		buffers[index] = { buffer, offset, stride, hasStride };
		mask |= 1u << index;
	} else {
		mask &= ~(1u << index);
	}
}

- (id) forwardingTargetForSelector: (SEL) sel { return _target; }
- (NSMethodSignature*) methodSignatureForSelector: (SEL) sel { return [(NSObject*)_target methodSignatureForSelector: sel]; }
- (void) forwardInvocation: (NSInvocation*) invocation { [invocation invokeWithTarget: _target]; }
- (BOOL) respondsToSelector: (SEL) sel { return [_target respondsToSelector: sel]; }
- (BOOL) conformsToProtocol: (Protocol*) protocol { return [_target conformsToProtocol: protocol]; }

- (void) setVertexBuffer: (id<MTLBuffer>) buffer offset: (NSUInteger) offset atIndex: (NSUInteger) index {
	mvkDGCCapture(_vertex, _vertexMask, index, buffer, offset, 0, false);
	[_target setVertexBuffer: buffer offset: offset atIndex: index];
}
- (void) setVertexBuffer: (id<MTLBuffer>) buffer offset: (NSUInteger) offset attributeStride: (NSUInteger) stride atIndex: (NSUInteger) index {
	mvkDGCCapture(_vertex, _vertexMask, index, buffer, offset, stride, true);
	[_target setVertexBuffer: buffer offset: offset attributeStride: stride atIndex: index];
}
- (void) setVertexBufferOffset: (NSUInteger) offset atIndex: (NSUInteger) index {
	if (index < kMVKMaxBufferCount) { _vertex[index].offset = offset; }
	[_target setVertexBufferOffset: offset atIndex: index];
}
- (void) setVertexBufferOffset: (NSUInteger) offset attributeStride: (NSUInteger) stride atIndex: (NSUInteger) index {
	if (index < kMVKMaxBufferCount) { _vertex[index].offset = offset; _vertex[index].stride = stride; }
	[_target setVertexBufferOffset: offset attributeStride: stride atIndex: index];
}
- (void) setVertexBuffers: (const id<MTLBuffer>*) buffers offsets: (const NSUInteger*) offsets withRange: (NSRange) range {
	for (NSUInteger i = 0; i < range.length; i++) { mvkDGCCapture(_vertex, _vertexMask, range.location + i, buffers[i], offsets[i], 0, false); }
	[_target setVertexBuffers: buffers offsets: offsets withRange: range];
}
- (void) setVertexBytes: (const void*) bytes length: (NSUInteger) length atIndex: (NSUInteger) index {
	const MVKMTLBufferAllocation* alloc = _cmdEncoder->copyToTempMTLBufferAllocation(bytes, length);
	mvkDGCCapture(_vertex, _vertexMask, index, alloc->_mtlBuffer, alloc->_offset, 0, false);
	[_target setVertexBytes: bytes length: length atIndex: index];
}
- (void) setVertexBytes: (const void*) bytes length: (NSUInteger) length attributeStride: (NSUInteger) stride atIndex: (NSUInteger) index {
	const MVKMTLBufferAllocation* alloc = _cmdEncoder->copyToTempMTLBufferAllocation(bytes, length);
	mvkDGCCapture(_vertex, _vertexMask, index, alloc->_mtlBuffer, alloc->_offset, stride, true);
	[_target setVertexBytes: bytes length: length attributeStride: stride atIndex: index];
}
- (void) setFragmentBuffer: (id<MTLBuffer>) buffer offset: (NSUInteger) offset atIndex: (NSUInteger) index {
	mvkDGCCapture(_fragment, _fragmentMask, index, buffer, offset, 0, false);
	[_target setFragmentBuffer: buffer offset: offset atIndex: index];
}
- (void) setFragmentBufferOffset: (NSUInteger) offset atIndex: (NSUInteger) index {
	if (index < kMVKMaxBufferCount) { _fragment[index].offset = offset; }
	[_target setFragmentBufferOffset: offset atIndex: index];
}
- (void) setFragmentBuffers: (const id<MTLBuffer>*) buffers offsets: (const NSUInteger*) offsets withRange: (NSRange) range {
	for (NSUInteger i = 0; i < range.length; i++) { mvkDGCCapture(_fragment, _fragmentMask, range.location + i, buffers[i], offsets[i], 0, false); }
	[_target setFragmentBuffers: buffers offsets: offsets withRange: range];
}
- (void) setFragmentBytes: (const void*) bytes length: (NSUInteger) length atIndex: (NSUInteger) index {
	const MVKMTLBufferAllocation* alloc = _cmdEncoder->copyToTempMTLBufferAllocation(bytes, length);
	mvkDGCCapture(_fragment, _fragmentMask, index, alloc->_mtlBuffer, alloc->_offset, 0, false);
	[_target setFragmentBytes: bytes length: length atIndex: index];
}

@end

// These match the structures of the cmdExecuteGeneratedCommands kernels (MVKCommandPipelineStateFactoryShaderSource.h).
struct MVKDGCParams {
	uint32_t sequenceCount;
	uint32_t stride;
	uint32_t pushConstantsStride;
	uint32_t pushConstantsSize;
	uint32_t argsSize;
	uint32_t actionOffset;
	uint32_t tokenCount;
	uint32_t hasCount;
};

struct MVKDGCBufferEntry {
	uint64_t address;
	uint32_t stride;
	uint32_t flags;		// 1: the sequence's push constants (address + sequence * pushConstantsStride); 2: with a stride.
};

struct MVKDGCBindings {
	MVKDGCBufferEntry vertexBuffers[kMVKMaxBufferCount];
	MVKDGCBufferEntry fragmentBuffers[kMVKMaxBufferCount];
	uint64_t indexAddress;
	uint32_t indexType;
	uint32_t primitiveType;
	uint32_t vertexMask;
	uint32_t fragmentMask;
	uint32_t pushConstantsStride;
	uint32_t viewCount;
};

struct MVKDGCVertexBufferToken {
	uint32_t streamOffset;
	uint32_t index;
	uint32_t hasStride;
	uint32_t pad;
};

struct MVKDGCICBParams {
	uint32_t sequenceCount;
	uint32_t stride;
	uint32_t actionOffset;
	uint32_t isIndexed;
	uint32_t hasCount;
	uint32_t vertexBufferTokenCount;
	uint32_t indexBufferStreamOffset;
	uint32_t indexBufferDXGI;
};

// Returns the variant of the pipeline that draws from an indirect command buffer, if it can, or nil.
static id<MTLRenderPipelineState> mvkGetDGCIndirectPipelineState(MVKCommandEncoder* cmdEncoder, MVKGraphicsPipeline* pipeline) {
	if ( !pipeline || pipeline->isTessellationPipeline() || pipeline->getVkPrimitiveTopology() == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN ) { return nil; }
	// Multiview draws each view as an instance, or each in a Metal pass of its own.
	if (cmdEncoder->getSubpass()->isMultiview() && !cmdEncoder->getPhysicalDevice()->canUseInstancingForMultiview()) { return nil; }
	return pipeline->getIndirectPipelineState();
}

void MVKCmdExecuteGeneratedCommands::encode(MVKCommandEncoder* cmdEncoder) {
	if ( !_maxSequenceCount || !_layout || _layout->_actionType == VK_INDIRECT_COMMANDS_TOKEN_TYPE_MAX_ENUM_EXT ) { return; }

	bool isDispatch = _layout->_actionType == VK_INDIRECT_COMMANDS_TOKEN_TYPE_DISPATCH_EXT;
	bool isIndexed = _layout->_actionType == VK_INDIRECT_COMMANDS_TOKEN_TYPE_DRAW_INDEXED_EXT;
	if ( !isDispatch ) { cmdEncoder->restartMetalRenderPassIfNeeded(); }

	uint32_t argsSize;
	switch (_layout->_actionType) {
		case VK_INDIRECT_COMMANDS_TOKEN_TYPE_DRAW_EXT:         argsSize = sizeof(VkDrawIndirectCommand); break;
		case VK_INDIRECT_COMMANDS_TOKEN_TYPE_DRAW_INDEXED_EXT: argsSize = sizeof(VkDrawIndexedIndirectCommand); break;
		default:                                               argsSize = sizeof(VkDispatchIndirectCommand); break;
	}
	// Each sequence's push constants are the current ones, with the tokens' ranges set.
	const auto& pushConstants = cmdEncoder->getState().vkShared()._pushConstants;
	uint32_t pcSize = (std::max<uint32_t>((uint32_t)pushConstants.size(), _layout->_pushConstantsSize) + 3) & ~3u;
	uint32_t pcStride = _layout->_pushConstantTokens.empty() ? 0 : (pcSize + 15) & ~15u;
	auto* args = cmdEncoder->getTempMTLBuffer(_maxSequenceCount * argsSize, true);
	auto* pcBuff = pcStride ? cmdEncoder->getTempMTLBuffer(_maxSequenceCount * pcStride, true) : nullptr;

	// Sequences that bind vertex or index buffers draw from an indirect command buffer that a kernel encodes.
	id<MTLRenderPipelineState> icbPipelineState = nil;
	id<MTLIndirectCommandBuffer> icb = nil;
	const MVKMTLBufferAllocation* icbBindings = nullptr;
	MVKGraphicsPipeline* pipeline = cmdEncoder->getGraphicsPipeline();
	if ( !isDispatch && _layout->hasBufferTokens() ) {
		icbPipelineState = mvkGetDGCIndirectPipelineState(cmdEncoder, pipeline);
		if (icbPipelineState) {
			icb = cmdEncoder->getDevice()->acquireDGCIndirectCommandBuffer(_maxSequenceCount);	// retained
			icbBindings = cmdEncoder->getTempMTLBuffer(sizeof(MVKDGCBindings));
		}
		if ( !icb ) {
			static bool warned = false;
			if ( !warned ) {
				warned = true;
				MVKLogWarn("vkCmdExecuteGeneratedCommandsEXT(): Vertex and index buffer tokens can't be applied with this pipeline, and are ignored.");
			}
		}
	}

	// The indirect command buffer's draws read the bound index buffer, which Metal can't read 8-bit indices from.
	MVKIndexMTLBufferBinding indexBuffer = cmdEncoder->getVkGraphics()._indexBuffer;
	if (icb && isIndexed && _layout->_indexBufferStreamOffset == ~0u && indexBuffer.mtlBuffer && indexBuffer.vkIndexType == VK_INDEX_TYPE_UINT8) {
		auto* converted = convertUint8IndexBuffer(cmdEncoder, indexBuffer);
		indexBuffer.mtlBuffer = converted->_mtlBuffer;
		indexBuffer.offset = converted->_offset;
	}

	bool isRendering = cmdEncoder->_mtlRenderEncoder != nil;
	if (isRendering) { cmdEncoder->encodeStoreActions(true); }
	id<MTLComputeCommandEncoder> mtlEncoder = cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDrawIndirectConvertBuffers);
	auto& mtlCompute = cmdEncoder->getMtlCompute();
	id<MTLComputePipelineState> expandState = cmdEncoder->getCommandEncodingPool()->getCmdExecuteGeneratedCommandsExpandMTLComputePipelineState();
	mtlCompute.bindPipeline(mtlEncoder, expandState);
	mtlCompute.bindBuffer(mtlEncoder, _mtlStream, _mtlStreamOffset, 0);
	mtlCompute.bindBuffer(mtlEncoder, _mtlCount ? _mtlCount : args->_mtlBuffer, _mtlCount ? _mtlCountOffset : args->_offset, 1);
	MVKDGCParams params = { _maxSequenceCount, _layout->_stride, pcStride, pcSize, argsSize, _layout->_actionOffset,
							(uint32_t)_layout->_pushConstantTokens.size(), _mtlCount != nil };
	mtlCompute.bindBytes(mtlEncoder, &params, sizeof(params), 2);
	MVKIndirectCommandsLayout::PushConstantToken noPCToken = {};
	mtlCompute.bindBytes(mtlEncoder, params.tokenCount ? (const void*)_layout->_pushConstantTokens.data() : &noPCToken,
						 std::max<size_t>(params.tokenCount, 1) * sizeof(noPCToken), 3);
	MVKSmallVector<uint8_t, 256> basePushConstants(std::max<uint32_t>(pcSize, 4), 0);
	if ( !pushConstants.empty() ) { memcpy(basePushConstants.data(), pushConstants.data(), pushConstants.size()); }
	mtlCompute.bindBytes(mtlEncoder, basePushConstants.data(), basePushConstants.size(), 4);
	mtlCompute.bindBuffer(mtlEncoder, args->_mtlBuffer, args->_offset, 5);
	mtlCompute.bindBuffer(mtlEncoder, pcBuff ? pcBuff->_mtlBuffer : args->_mtlBuffer, pcBuff ? pcBuff->_offset : args->_offset, 6);
	[mtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_maxSequenceCount, expandState.threadExecutionWidth), 1, 1)
			   threadsPerThreadgroup: MTLSizeMake(expandState.threadExecutionWidth, 1, 1)];

	if (icb) {
		// The kernel reads the bindings, which are filled in once the render pass begins again and binds them all.
		id<MTLComputePipelineState> icbState = cmdEncoder->getCommandEncodingPool()->getCmdExecuteGeneratedCommandsICBMTLComputePipelineState();
		bool dynamicStride = pipeline->getDynamicStateFlags().has(MVKRenderStateFlag::VertexStride);
		MVKSmallVector<MVKDGCVertexBufferToken, 4> vbTokens;
		for (auto& tok : _layout->_vertexBufferTokens) {
			vbTokens.push_back({ tok.streamOffset, pipeline->getMetalBufferIndexForVertexAttributeBinding(tok.binding), dynamicStride, 0 });
		}
		MVKDGCVertexBufferToken noVBToken = {};
		MVKDGCICBParams icbParams = { _maxSequenceCount, _layout->_stride, _layout->_actionOffset, isIndexed, _mtlCount != nil,
									  (uint32_t)vbTokens.size(), _layout->_indexBufferStreamOffset, _layout->_indexBufferDXGI };
		MTLResourceID icbID = icb.gpuResourceID;
		mtlCompute.bindPipeline(mtlEncoder, icbState);
		mtlCompute.bindBytes(mtlEncoder, &icbID, sizeof(icbID), 0);
		mtlCompute.bindBuffer(mtlEncoder, _mtlStream, _mtlStreamOffset, 1);
		mtlCompute.bindBuffer(mtlEncoder, _mtlCount ? _mtlCount : args->_mtlBuffer, _mtlCount ? _mtlCountOffset : args->_offset, 2);
		mtlCompute.bindBytes(mtlEncoder, &icbParams, sizeof(icbParams), 3);
		mtlCompute.bindBytes(mtlEncoder, vbTokens.empty() ? &noVBToken : vbTokens.data(), std::max<size_t>(vbTokens.size(), 1) * sizeof(noVBToken), 4);
		mtlCompute.bindBuffer(mtlEncoder, icbBindings->_mtlBuffer, icbBindings->_offset, 5);
		[mtlEncoder useResource: icb usage: MTLResourceUsageWrite];
		[mtlEncoder dispatchThreadgroups: MTLSizeMake(mvkCeilingDivide<NSUInteger>(_maxSequenceCount, icbState.threadExecutionWidth), 1, 1)
				   threadsPerThreadgroup: MTLSizeMake(icbState.threadExecutionWidth, 1, 1)];
	}
	// The kernels' buffers took the places of the descriptor sets' and others the Vulkan state still has bound there.
	mtlCompute.reset();
	if (isRendering) { cmdEncoder->beginMetalRenderPass(kMVKCommandUseRestartSubpass); }

	if (icb) {
		encodeIndirectCommandBuffer(cmdEncoder, icb, icbPipelineState, icbBindings, indexBuffer, pcBuff, pcStride);
	} else {
		encodeSequences(cmdEncoder, args, argsSize, pcBuff, pcStride);
	}
}

// Each sequence as a draw or dispatch of its own, with its push constants of pcBuff (if any) and its arguments of args.
void MVKCmdExecuteGeneratedCommands::encodeSequences(MVKCommandEncoder* cmdEncoder,
													 const MVKMTLBufferAllocation* args,
													 uint32_t argsSize,
													 const MVKMTLBufferAllocation* pcBuff,
													 uint32_t pcStride) {
	for (uint32_t i = 0; i < _maxSequenceCount; i++) {
		if (pcBuff) { cmdEncoder->getState().setPushConstantsBuffer(pcBuff->_mtlBuffer, pcBuff->_offset + i * pcStride); }
		NSUInteger argsOffset = args->_offset + i * argsSize;
		switch (_layout->_actionType) {
			case VK_INDIRECT_COMMANDS_TOKEN_TYPE_DRAW_EXT: {
				MVKCmdDrawIndirect cmd;
				cmd.setContent(cmdEncoder->_cmdBuffer, args->_mtlBuffer, argsOffset, 1, argsSize);
				cmd.encode(cmdEncoder);
				break;
			}
			case VK_INDIRECT_COMMANDS_TOKEN_TYPE_DRAW_INDEXED_EXT: {
				MVKCmdDrawIndexedIndirect cmd;
				cmd.setContent(cmdEncoder->_cmdBuffer, args->_mtlBuffer, argsOffset, 1, argsSize);
				cmd.encode(cmdEncoder);
				break;
			}
			default:
				cmdEncoder->finalizeDispatchState();
				[cmdEncoder->getMTLComputeEncoder(kMVKCommandUseDispatch) dispatchThreadgroupsWithIndirectBuffer: args->_mtlBuffer
																							indirectBufferOffset: argsOffset
																						   threadsPerThreadgroup: cmdEncoder->getComputePipeline()->getThreadgroupSize()];
				break;
		}
	}
	if (pcBuff) { cmdEncoder->getState().setPushConstantsBuffer(nil, 0); }
}

// Runs the indirect command buffer that the kernel encodes from the stream, with every buffer the bound pipeline
// uses captured into icbBindings, which the kernel reads. Push constants of pcBuff, if any, advance by pcStride a draw.
void MVKCmdExecuteGeneratedCommands::encodeIndirectCommandBuffer(MVKCommandEncoder* cmdEncoder,
																 id<MTLIndirectCommandBuffer> icb,
																 id<MTLRenderPipelineState> icbPipelineState,
																 const MVKMTLBufferAllocation* icbBindings,
																 const MVKIndexMTLBufferBinding& indexBuffer,
																 const MVKMTLBufferAllocation* pcBuff,
																 uint32_t pcStride) {
	// The render pass just began again, so preparing the draw binds everything the pipeline uses: capture it.
	if (pcBuff) { cmdEncoder->getState().setPushConstantsBuffer(pcBuff->_mtlBuffer, pcBuff->_offset); }
	id<MTLRenderCommandEncoder> mtlRender = cmdEncoder->_mtlRenderEncoder;
	MVKDGCBindingCapture* capture = [MVKDGCBindingCapture alloc];	// retained
	capture->_target = mtlRender;
	capture->_cmdEncoder = cmdEncoder;
	capture->_vertexMask = capture->_fragmentMask = 0;
	cmdEncoder->_mtlRenderEncoder = (id<MTLRenderCommandEncoder>)capture;
	cmdEncoder->finalizeDrawState(kMVKGraphicsStageRasterization);
	cmdEncoder->_mtlRenderEncoder = mtlRender;

	auto* bindings = (MVKDGCBindings*)icbBindings->getContents();
	mvkClear(bindings);
	auto fill = [&](MVKDGCBufferEntry* entries, const MVKDGCCapturedBuffer* captured, uint32_t mask) {
		for (uint32_t i = 0; i < kMVKMaxBufferCount; i++) {
			if ( !(mask & (1u << i)) ) { continue; }
			const auto& c = captured[i];
			bool isPushConstants = pcBuff && c.buffer == pcBuff->_mtlBuffer && c.offset == pcBuff->_offset;
			entries[i] = { c.buffer.gpuAddress + c.offset, (uint32_t)c.stride, (isPushConstants ? 1u : 0u) | (c.hasStride ? 2u : 0u) };
			[mtlRender useResource: c.buffer usage: MTLResourceUsageRead stages: MTLRenderStageVertex | MTLRenderStageFragment];
		}
	};
	fill(bindings->vertexBuffers, capture->_vertex, capture->_vertexMask);
	fill(bindings->fragmentBuffers, capture->_fragment, capture->_fragmentMask);
	bindings->vertexMask = capture->_vertexMask;
	bindings->fragmentMask = capture->_fragmentMask;
	[capture release];

	// Each sequence is a draw of its own, so its draw index is 0.
	MVKGraphicsPipeline* pipeline = cmdEncoder->getGraphicsPipeline();
	if (pipeline->needsDrawIdBuffer()) {
		uint32_t drawID = 0;
		const MVKMTLBufferAllocation* drawIDAlloc = cmdEncoder->copyToTempMTLBufferAllocation(&drawID, sizeof(drawID));
		uint32_t idx = pipeline->getImplicitBuffers(kMVKShaderStageVertex).ids[MVKImplicitBuffer::DrawId];
		bindings->vertexBuffers[idx] = { drawIDAlloc->_mtlBuffer.gpuAddress + drawIDAlloc->_offset, 0, 0 };
		bindings->vertexMask |= 1u << idx;
		[mtlRender useResource: drawIDAlloc->_mtlBuffer usage: MTLResourceUsageRead stages: MTLRenderStageVertex];
	}
	bindings->pushConstantsStride = pcStride;
	bindings->primitiveType = (uint32_t)cmdEncoder->getMtlGraphics().getPrimitiveType();
	auto* subpass = cmdEncoder->getSubpass();
	bindings->viewCount = subpass->isMultiview() ? subpass->getViewCountInMetalPass(cmdEncoder->getMultiviewPassIndex()) : 1;
	if (indexBuffer.mtlBuffer) {
		bindings->indexAddress = indexBuffer.mtlBuffer.gpuAddress + indexBuffer.offset;
		bindings->indexType = indexBuffer.mtlIndexType;
		[mtlRender useResource: indexBuffer.mtlBuffer usage: MTLResourceUsageRead stages: MTLRenderStageVertex];
	}

	// The tokens' buffers are found by address, so every GPU-addressable buffer must be resident to the vertex stage.
	auto& mtlShared = cmdEncoder->getState().mtlShared();
	cmdEncoder->getDevice()->encodeGPUAddressableBuffers(mtlShared._useResource, MVKResourceUsageStages::Vertex);
	mtlShared._useResource.bindAndResetGraphics(mtlRender);

	[mtlRender setRenderPipelineState: icbPipelineState];
	[mtlRender useResource: icb usage: MTLResourceUsageRead stages: MTLRenderStageVertex | MTLRenderStageFragment];
	[mtlRender executeCommandsInBuffer: icb withRange: NSMakeRange(0, _maxSequenceCount)];
	[mtlRender setRenderPipelineState: cmdEncoder->getMtlGraphics()._pipeline];

	// The draws set buffers of their own: bind them all again for the next draw.
	auto& mtlGraphics = cmdEncoder->getMtlGraphics();
	for (auto stage : { MVKMetalGraphicsStage::Vertex, MVKMetalGraphicsStage::Fragment }) {
		mtlGraphics._exists[stage].buffers.reset();
		mtlGraphics._exists[stage].descriptorSetData.reset();
	}
	if (pcBuff) { cmdEncoder->getState().setPushConstantsBuffer(nil, 0); }

	MVKDevice* device = cmdEncoder->getDevice();
	[cmdEncoder->_mtlCmdBuffer addCompletedHandler: ^(id<MTLCommandBuffer>) { device->releaseDGCIndirectCommandBuffer(icb); }];
}
