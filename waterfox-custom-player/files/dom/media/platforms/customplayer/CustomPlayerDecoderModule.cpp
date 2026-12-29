/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#include "CustomPlayerDecoderModule.h"

#include "CustomPlayerVideoDecoder.h"
#include "mozilla/Logging.h"
#include "nsThreadUtils.h"

namespace mozilla {

CustomPlayerDecoderModule::CustomPlayerDecoderModule(
    already_AddRefed<PlatformDecoderModule> aInner)
    : mInner(aInner) {
  MOZ_LOG_FMT(sPDMLog, LogLevel::Debug,
              "WaterfoxCustomPlayer: created decoder module wrapping '{}'",
              mInner ? mInner->Name() : "null");
}

/* static */
already_AddRefed<PlatformDecoderModule> CustomPlayerDecoderModule::Create(
    already_AddRefed<PlatformDecoderModule> aInner) {
  RefPtr<PlatformDecoderModule> inner = aInner;
  if (!inner) {
    MOZ_LOG_FMT(sPDMLog, LogLevel::Warning,
                "WaterfoxCustomPlayer: no inner decoder module to wrap");
    return nullptr;
  }
  RefPtr<PlatformDecoderModule> module =
      new CustomPlayerDecoderModule(inner.forget());
  return module.forget();
}

const char* CustomPlayerDecoderModule::Name() const {
  return "WaterfoxCustomPlayer";
}

nsresult CustomPlayerDecoderModule::Startup() {
  if (!mInner) {
    return NS_ERROR_FAILURE;
  }
  // Delegate initialization to the inner module so its decoders are ready to
  // be created exactly as on the regular FFmpeg PDM path.
  nsresult rv = mInner->Startup();
  MOZ_LOG_FMT(sPDMLog, LogLevel::Debug,
              "WaterfoxCustomPlayer: inner '{}' startup returned 0x{:x}",
              mInner->Name(), static_cast<uint32_t>(rv));
  return rv;
}

media::DecodeSupportSet CustomPlayerDecoderModule::SupportsMimeType(
    const nsACString& aMimeType,
    DecoderDoctorDiagnostics* aDiagnostics) const {
  if (!mInner) {
    return media::DecodeSupportSet{};
  }
  return mInner->SupportsMimeType(aMimeType, aDiagnostics);
}

media::DecodeSupportSet CustomPlayerDecoderModule::Supports(
    const SupportDecoderParams& aParams,
    DecoderDoctorDiagnostics* aDiagnostics) const {
  if (!mInner) {
    return media::DecodeSupportSet{};
  }
  // Delegate the full check so codec/alpha/low-latency/pref restrictions and
  // hardware-vs-software support reporting match the inner module.
  return mInner->Supports(aParams, aDiagnostics);
}

already_AddRefed<MediaDataDecoder>
CustomPlayerDecoderModule::CreateVideoDecoder(
    const CreateDecoderParams& aParams) {
  MOZ_ASSERT(mInner);
  if (!mInner) {
    return nullptr;
  }
  RefPtr<MediaDataDecoder> inner = mInner->CreateVideoDecoder(aParams);
  if (!inner) {
    return nullptr;
  }
  RefPtr<MediaDataDecoder> decoder =
      new CustomPlayerVideoDecoder(inner.forget());
  return decoder.forget();
}

already_AddRefed<MediaDataDecoder>
CustomPlayerDecoderModule::CreateAudioDecoder(
    const CreateDecoderParams& aParams) {
  MOZ_ASSERT(mInner);
  // Milestone 1: forward to the inner (FFmpeg) audio decoder. Next milestone,
  // this is where the custom player backend/presentation hook selects a Rust
  // media engine audio decoder instead.
  return mInner->CreateAudioDecoder(aParams);
}

RefPtr<PlatformDecoderModule::CreateDecoderPromise>
CustomPlayerDecoderModule::AsyncCreateDecoder(
    const CreateDecoderParams& aParams) {
  if (!mInner) {
    return CreateDecoderPromise::CreateAndReject(
        MediaResult(NS_ERROR_DOM_MEDIA_FATAL_ERR,
                    "WaterfoxCustomPlayer has no inner decoder module"),
        __func__);
  }
  if (!aParams.mConfig.IsVideo()) {
    return mInner->AsyncCreateDecoder(aParams);
  }
  return mInner->AsyncCreateDecoder(aParams)
      ->Then(
          GetCurrentSerialEventTarget(), __func__,
          [](RefPtr<MediaDataDecoder>&& aDecoder) {
            RefPtr<MediaDataDecoder> decoder =
                new CustomPlayerVideoDecoder(aDecoder.forget());
            return CustomPlayerDecoderModule::CreateDecoderPromise::
                CreateAndResolve(decoder, __func__);
          },
          [](const MediaResult& aError) {
            return CustomPlayerDecoderModule::CreateDecoderPromise::
                CreateAndReject(aError, __func__);
          });
}

}  // namespace mozilla
