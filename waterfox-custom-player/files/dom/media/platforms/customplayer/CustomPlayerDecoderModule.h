/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#if !defined(CustomPlayerDecoderModule_h_)
#  define CustomPlayerDecoderModule_h_

#  include "PlatformDecoderModule.h"
#  include "mozilla/RefPtr.h"

namespace mozilla {

// PlatformDecoderModule wrapper selecting the Waterfox custom media engine
// path. It owns and forwards to an inner PlatformDecoderModule (the FFmpeg
// decoder module) while wrapping video decoders in CustomPlayerVideoDecoder to
// establish the presentation/diagnostics hook for the custom player.
//
// Next milestone hook: replace the forwarding CreateVideoDecoder /
// CreateAudioDecoder / AsyncCreateDecoder paths with the Rust media engine
// backend, using mInner as a fallback where appropriate.
class CustomPlayerDecoderModule final : public PlatformDecoderModule {
 public:
  // Creates a wrapper owning aInner. Returns nullptr if aInner is null.
  static already_AddRefed<PlatformDecoderModule> Create(
      already_AddRefed<PlatformDecoderModule> aInner);

  explicit CustomPlayerDecoderModule(
      already_AddRefed<PlatformDecoderModule> aInner);

  const char* Name() const override;
  nsresult Startup() override;

  media::DecodeSupportSet SupportsMimeType(
      const nsACString& aMimeType,
      DecoderDoctorDiagnostics* aDiagnostics) const override;

  media::DecodeSupportSet Supports(
      const SupportDecoderParams& aParams,
      DecoderDoctorDiagnostics* aDiagnostics) const override;

  already_AddRefed<MediaDataDecoder> CreateVideoDecoder(
      const CreateDecoderParams& aParams) override;

  already_AddRefed<MediaDataDecoder> CreateAudioDecoder(
      const CreateDecoderParams& aParams) override;

  RefPtr<CreateDecoderPromise> AsyncCreateDecoder(
      const CreateDecoderParams& aParams) override;

 private:
  ~CustomPlayerDecoderModule() override = default;

  // Inner decoder module whose lifetime is tied to this module. Non-null for
  // wrapper instances created through Create().
  RefPtr<PlatformDecoderModule> mInner;
};

}  // namespace mozilla

#endif  // CustomPlayerDecoderModule_h_
