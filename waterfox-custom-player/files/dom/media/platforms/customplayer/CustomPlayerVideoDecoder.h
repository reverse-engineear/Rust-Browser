/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

#if !defined(CustomPlayerVideoDecoder_h_)
#  define CustomPlayerVideoDecoder_h_

#  include "PlatformDecoderModule.h"
#  include "mozilla/RefPtr.h"

namespace mozilla {

DDLoggedTypeDeclNameAndBase(CustomPlayerVideoDecoder, MediaDataDecoder);

// Video decoder adapter for the Waterfox custom player path. It currently
// forwards to an inner MediaDataDecoder (the FFmpeg video decoder) while
// exposing a distinct presentation identity for diagnostics. Future work will
// replace the inner decode path with the Rust media engine C ABI
// (waterfox_custom_player_*) and shared-memory video frames.
class CustomPlayerVideoDecoder final
    : public MediaDataDecoder,
      public DecoderDoctorLifeLogger<CustomPlayerVideoDecoder> {
 public:
  NS_INLINE_DECL_THREADSAFE_REFCOUNTING(CustomPlayerVideoDecoder, final)

  explicit CustomPlayerVideoDecoder(
      already_AddRefed<MediaDataDecoder> aInner);

  RefPtr<InitPromise> Init() override;
  RefPtr<DecodePromise> Decode(MediaRawData* aSample) override;
  bool CanDecodeBatch() const override;
  RefPtr<DecodePromise> DecodeBatch(
      nsTArray<RefPtr<MediaRawData>>&& aSamples) override;
  RefPtr<DecodePromise> Drain() override;
  RefPtr<FlushPromise> Flush() override;
  RefPtr<ShutdownPromise> Shutdown() override;
  bool IsHardwareAccelerated(nsACString& aFailureReason) const override;
  nsCString GetDescriptionName() const override;
  nsCString GetProcessName() const override;
  nsCString GetCodecName() const override;
  void SetSeekThreshold(const media::TimeUnit& aTime) override;
  bool SupportDecoderRecycling() const override;
  bool ShouldDecoderAlwaysBeRecycled() const override;
  ConversionRequired NeedsConversion() const override;
  Maybe<PropertyValue> GetDecodeProperty(PropertyName aName) const override;

 private:
  ~CustomPlayerVideoDecoder() override = default;

  // Null is handled gracefully so a failed inner decoder creation cannot crash
  // Init/Decode/Shutdown.
  RefPtr<MediaDataDecoder> mInner;
};

}  // namespace mozilla

#endif  // CustomPlayerVideoDecoder_h_
