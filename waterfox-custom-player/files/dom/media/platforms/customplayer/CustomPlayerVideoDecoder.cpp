/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "CustomPlayerVideoDecoder.h"

namespace mozilla {

CustomPlayerVideoDecoder::CustomPlayerVideoDecoder(
    already_AddRefed<MediaDataDecoder> aInner)
    : mInner(aInner) {
  DDLINKCHILD("inner decoder", mInner.get());
}

RefPtr<MediaDataDecoder::InitPromise> CustomPlayerVideoDecoder::Init() {
  if (!mInner) {
    return InitPromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner video decoder"_ns),
        __func__);
  }
  return mInner->Init();
}

RefPtr<MediaDataDecoder::DecodePromise> CustomPlayerVideoDecoder::Decode(
    MediaRawData* aSample) {
  // Future Rust FFI attachment point: decode through
  // waterfox_custom_player_decode() and wrap shared-memory frames into
  // MediaData instead of forwarding to the inner decoder.
  if (!mInner) {
    return DecodePromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner video decoder"_ns),
        __func__);
  }
  return mInner->Decode(aSample);
}

bool CustomPlayerVideoDecoder::CanDecodeBatch() const {
  return mInner && mInner->CanDecodeBatch();
}

RefPtr<MediaDataDecoder::DecodePromise> CustomPlayerVideoDecoder::DecodeBatch(
    nsTArray<RefPtr<MediaRawData>>&& aSamples) {
  // Future Rust FFI attachment point: batch decode through the custom player
  // engine and return shared-memory frames.
  if (!mInner) {
    return DecodePromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner video decoder"_ns),
        __func__);
  }
  return mInner->DecodeBatch(std::move(aSamples));
}

RefPtr<MediaDataDecoder::DecodePromise> CustomPlayerVideoDecoder::Drain() {
  if (!mInner) {
    return DecodePromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner video decoder"_ns),
        __func__);
  }
  return mInner->Drain();
}

RefPtr<MediaDataDecoder::FlushPromise> CustomPlayerVideoDecoder::Flush() {
  if (!mInner) {
    return FlushPromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner video decoder"_ns),
        __func__);
  }
  return mInner->Flush();
}

RefPtr<MediaDataDecoder::ShutdownPromise>
CustomPlayerVideoDecoder::Shutdown() {
  if (!mInner) {
    return ShutdownPromise::CreateAndResolve(true, __func__);
  }
  return mInner->Shutdown();
}

bool CustomPlayerVideoDecoder::IsHardwareAccelerated(
    nsACString& aFailureReason) const {
  if (!mInner) {
    aFailureReason.AssignLiteral(
        "WaterfoxCustomPlayer has no inner video decoder");
    return false;
  }
  return mInner->IsHardwareAccelerated(aFailureReason);
}

nsCString CustomPlayerVideoDecoder::GetDescriptionName() const {
  nsCString description = "WaterfoxCustomPlayer/"_ns;
  description.Append(mInner ? mInner->GetDescriptionName() : "null"_ns);
  return description;
}

nsCString CustomPlayerVideoDecoder::GetProcessName() const {
  if (!mInner) {
    return MediaDataDecoder::GetProcessName();
  }
  return mInner->GetProcessName();
}

nsCString CustomPlayerVideoDecoder::GetCodecName() const {
  if (!mInner) {
    return "unknown"_ns;
  }
  return mInner->GetCodecName();
}

void CustomPlayerVideoDecoder::SetSeekThreshold(
    const media::TimeUnit& aTime) {
  if (mInner) {
    mInner->SetSeekThreshold(aTime);
  }
}

bool CustomPlayerVideoDecoder::SupportDecoderRecycling() const {
  return mInner && mInner->SupportDecoderRecycling();
}

bool CustomPlayerVideoDecoder::ShouldDecoderAlwaysBeRecycled() const {
  return mInner && mInner->ShouldDecoderAlwaysBeRecycled();
}

MediaDataDecoder::ConversionRequired CustomPlayerVideoDecoder::NeedsConversion()
    const {
  if (!mInner) {
    return ConversionRequired::kNeedNone;
  }
  return mInner->NeedsConversion();
}

Maybe<MediaDataDecoder::PropertyValue>
CustomPlayerVideoDecoder::GetDecodeProperty(PropertyName aName) const {
  if (!mInner) {
    return Nothing();
  }
  return mInner->GetDecodeProperty(aName);
}

}  // namespace mozilla
