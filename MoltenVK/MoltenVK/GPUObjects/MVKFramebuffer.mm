/*
 * MVKFramebuffer.mm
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

#include "MVKFramebuffer.h"
#include "MVKRenderPass.h"

using namespace std;


#pragma mark MVKFramebuffer

id<MTLTexture> MVKFramebuffer::getDummyAttachmentMTLTexture(MVKRenderSubpass* subpass, uint32_t passIdx) {
	if (_mtlDummyTex) { return _mtlDummyTex; }

	// Lock and check again in case another thread has created the texture.
	lock_guard<mutex> lock(_lock);
	if (_mtlDummyTex) { return _mtlDummyTex; }

	VkExtent2D fbExtent = getExtent2D();
	uint32_t fbLayerCount = getLayerCount();
	uint32_t sampleCount = mvkSampleCountFromVkSampleCountFlagBits(subpass->getDefaultSampleCount());
	MTLTextureDescriptor* mtlTexDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat: MTLPixelFormatR8Unorm width: fbExtent.width height: fbExtent.height mipmapped: NO];
	if (subpass->isMultiview()) {
		if (sampleCount > 1 && getMetalFeatures().multisampleLayeredRendering) {
			mtlTexDesc.textureType = MTLTextureType2DMultisampleArray;
			mtlTexDesc.sampleCount = sampleCount;
		} else {
			mtlTexDesc.textureType = MTLTextureType2DArray;
		}
		mtlTexDesc.arrayLength = subpass->getViewCountInMetalPass(passIdx);
	} else if (fbLayerCount > 1) {
		if (sampleCount > 1 && getMetalFeatures().multisampleLayeredRendering) {
			mtlTexDesc.textureType = MTLTextureType2DMultisampleArray;
			mtlTexDesc.sampleCount = sampleCount;
		} else {
			mtlTexDesc.textureType = MTLTextureType2DArray;
		}
		mtlTexDesc.arrayLength = fbLayerCount;
	} else if (sampleCount > 1) {
		mtlTexDesc.textureType = MTLTextureType2DMultisample;
		mtlTexDesc.sampleCount = sampleCount;
	}
	mtlTexDesc.storageMode = MTLStorageModeMemoryless;
	mtlTexDesc.usage = MTLTextureUsageRenderTarget;

	_mtlDummyTex = [getMTLDevice() newTextureWithDescriptor: mtlTexDesc];	// retained
	[_mtlDummyTex setPurgeableState: MTLPurgeableStateVolatile];

	return _mtlDummyTex;
}

MVKFramebuffer::MVKFramebuffer(MVKDevice* device,
							   const VkFramebufferCreateInfo* pCreateInfo) : MVKVulkanAPIDeviceObject(device) {
	_layerCount = pCreateInfo->layers;
    _extent = { .width = pCreateInfo->width, .height = pCreateInfo->height };

	// If this is not an image-less framebuffer, add the attachments
	if ( !mvkIsAnyFlagEnabled(pCreateInfo->flags, VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT) ) {
		_attachments.reserve(pCreateInfo->attachmentCount);
		for (uint32_t i = 0; i < pCreateInfo->attachmentCount; i++) {
			_attachments.push_back((MVKImageView*)pCreateInfo->pAttachments[i]);
		}
	}

	validateLayeredAttachments();
}
MVKFramebuffer::MVKFramebuffer(MVKDevice* device,
							   const VkRenderingInfo* pRenderingInfo) : MVKVulkanAPIDeviceObject(device) {
	_layerCount = pRenderingInfo->layerCount;
	_extent = {};

	// Assemble the list of attachments. This must be done identically to how the dynamic renderpass assembles attachments.
	uint32_t attCnt = 0;
	MVKRenderingAttachmentIterator attIter(pRenderingInfo);
	attIter.iterate([&](const VkRenderingAttachmentInfo* pAttInfo, VkImageAspectFlagBits aspect, MVKImageView* imgView, bool isResolveAttachment)->void {
		attCnt++;
	});
	_attachments.reserve(attCnt);
	attIter.iterate([&](const VkRenderingAttachmentInfo* pAttInfo, VkImageAspectFlagBits aspect, MVKImageView* imgView, bool isResolveAttachment)->void {
		_attachments.push_back(imgView);
		if (imgView) {
			_extent = mvkVkExtent2DFromVkExtent3D(imgView->getExtent3D());
		}
	});

	validateLayeredAttachments();
}

// Layered rendering is a property of the framebuffer, not of an individual image view: Vulkan
// constrains VkFramebufferCreateInfo::layers via maxFramebufferLayers, while a multi-layer
// image view remains legal for sampling on devices without layered rendering.  Keeping this
// check here also ensures a real layered render target still fails cleanly.
void MVKFramebuffer::validateLayeredAttachments() {
	if (_layerCount <= 1) { return; }

	// VkFramebufferCreateInfo::layers is constrained by maxFramebufferLayers, which MoltenVK
	// derives from the Metal layered-rendering capability (1 on devices without it).
	const uint32_t maxLayers = getDeviceProperties().limits.maxFramebufferLayers;
	if (_layerCount > maxLayers) {
		setConfigurationResult(reportError(VK_ERROR_FEATURE_NOT_PRESENT,
										   "vkCreateFramebuffer() : Framebuffer has %u layers but maxFramebufferLayers is %u.",
										   _layerCount, maxLayers));
		return;
	}
	if ( !getMetalFeatures().multisampleLayeredRendering ) {
		for (MVKImageView* att : _attachments) {
			if (att && att->getSampleCount() != VK_SAMPLE_COUNT_1_BIT) {
				setConfigurationResult(reportError(VK_ERROR_FEATURE_NOT_PRESENT,
												   "vkCreateFramebuffer() : This device does not support multisampled layered framebuffers."));
				return;
			}
		}
	}
}

MVKFramebuffer::~MVKFramebuffer() {
	[_mtlDummyTex release];
}
