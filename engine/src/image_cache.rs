//! Phase 2 image decoding and cache for the browser renderer.
//!
//! Scope:
//! - Strict, capped decoding of PNG, JPEG, WebP (lossless + lossy via
//!   `image-webp`) and GIF (first frame only) into **straight (non-premultiplied)
//!   RGBA8**, `sRGB`-ish pixels. No ICC/color management, EXIF orientation,
//!   animation playback or AVIF are implemented here.
//! - Bounded LRU [`ImageCache`] keyed by URI/content id/hash, storing
//!   `Arc<DecodedImage>` with hit/miss/eviction/byte statistics.
//! - [`ImageResource`] / [`ImageResourceTable`] giving stable monotonically
//!   allocated `u64` IDs and texture bytes ready for a GPU upload
//!   (`crate::renderer::{ResourceId, TextureDesc}`).
//! - A synthesized solid-color placeholder/missing-image helper.
//!
//! Notes for renderers:
//! - [`DecodedImage::rgba`] is 8 bits/channel, 4 bytes/pixel, row-major,
//!   **straight alpha** (`RGBA_IS_PREMULTIPLIED == false`). When uploading to
//!   an `Rgba8UnormSrgb`/`Rgba8Unorm` texture, use straight-alpha blending
//!   (src alpha, one-minus-src-alpha) or convert to premultiplied explicitly.
//!   GPU upload itself lives outside this module.
//! - Decoding never trusts image headers: input bytes, dimensions, pixel count
//!   and both raw decode and RGBA output allocations are checked before
//!   decoding, and decoder panics are converted to errors.

use image::ImageDecoder as _;
use std::collections::{HashMap, VecDeque};
#[cfg(test)]
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};

pub const RGBA_CHANNELS: usize = 4;

/// Pixel layout of [`DecodedImage::rgba`]: straight (non-premultiplied) alpha.
pub const RGBA_IS_PREMULTIPLIED: bool = false;

pub const DEFAULT_MAX_INPUT_BYTES: usize = 32 * 1024 * 1024;
pub const DEFAULT_MAX_DIMENSION: u32 = 8192;
pub const DEFAULT_MAX_PIXELS: u64 = 32_000_000;
pub const DEFAULT_MAX_DECODE_BYTES: u64 = 128 * 1024 * 1024;

pub const DEFAULT_CACHE_MAX_ENTRIES: usize = 256;
pub const DEFAULT_CACHE_MAX_BYTES: usize = 64 * 1024 * 1024;

/// Default fill for a missing/broken image placeholder (opaque light gray).
pub const MISSING_IMAGE_COLOR: [u8; 4] = [0xD0, 0xD4, 0xD8, 0xFF];

/// Supported decoded image container formats.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ImageFormat {
    Png,
    Jpeg,
    WebP,
    Gif,
    /// Synthesized solid-color placeholder; never returned by [`detect_format`].
    Placeholder,
}

impl ImageFormat {
    pub fn as_str(self) -> &'static str {
        match self {
            ImageFormat::Png => "png",
            ImageFormat::Jpeg => "jpg",
            ImageFormat::WebP => "webp",
            ImageFormat::Gif => "gif",
            ImageFormat::Placeholder => "placeholder",
        }
    }

    pub fn mime_type(self) -> &'static str {
        match self {
            ImageFormat::Png => "image/png",
            ImageFormat::Jpeg => "image/jpeg",
            ImageFormat::WebP => "image/webp",
            ImageFormat::Gif => "image/gif",
            ImageFormat::Placeholder => "image/x-placeholder",
        }
    }

    fn from_image_format(format: image::ImageFormat) -> Option<Self> {
        match format {
            image::ImageFormat::Png => Some(ImageFormat::Png),
            image::ImageFormat::Jpeg => Some(ImageFormat::Jpeg),
            image::ImageFormat::WebP => Some(ImageFormat::WebP),
            image::ImageFormat::Gif => Some(ImageFormat::Gif),
            _ => None,
        }
    }
}

/// Strict decode limits. All defaults are deliberately conservative for a
/// browser content process.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DecodeLimits {
    /// Maximum encoded input size in bytes (before any format parsing).
    pub max_input_bytes: usize,
    /// Maximum width and height in pixels (checked independently).
    pub max_dimension: u32,
    /// Maximum `width * height` pixel count.
    pub max_pixels: u64,
    /// Maximum decoder working allocation and RGBA output allocation in bytes.
    pub max_decode_bytes: u64,
}

impl Default for DecodeLimits {
    fn default() -> Self {
        Self {
            max_input_bytes: DEFAULT_MAX_INPUT_BYTES,
            max_dimension: DEFAULT_MAX_DIMENSION,
            max_pixels: DEFAULT_MAX_PIXELS,
            max_decode_bytes: DEFAULT_MAX_DECODE_BYTES,
        }
    }
}

impl DecodeLimits {
    /// Validate non-zero, bounded dimensions and pixel count.
    pub fn validate_dimensions(
        &self,
        width: u32,
        height: u32,
    ) -> Result<(), ImageDecodeError> {
        if width == 0 || height == 0 {
            return Err(ImageDecodeError::ZeroDimension { width, height });
        }
        if width > self.max_dimension || height > self.max_dimension {
            return Err(ImageDecodeError::DimensionTooLarge {
                width,
                height,
                max_dimension: self.max_dimension,
            });
        }
        let pixels = u64::from(width) * u64::from(height);
        if pixels > self.max_pixels {
            return Err(ImageDecodeError::PixelCountTooLarge {
                width,
                height,
                pixels,
                max_pixels: self.max_pixels,
            });
        }
        Ok(())
    }

    /// Validate dimensions and compute the RGBA8 output byte length, enforcing
    /// [`DecodeLimits::max_decode_bytes`].
    pub fn validate_rgba_allocation(
        &self,
        width: u32,
        height: u32,
    ) -> Result<usize, ImageDecodeError> {
        self.validate_dimensions(width, height)?;
        let pixels = u64::from(width) * u64::from(height);
        let bytes = pixels.saturating_mul(RGBA_CHANNELS as u64);
        if bytes > self.max_decode_bytes {
            return Err(ImageDecodeError::AllocationTooLarge {
                bytes,
                max_bytes: self.max_decode_bytes,
            });
        }
        usize::try_from(bytes).map_err(|_| ImageDecodeError::AllocationTooLarge {
            bytes,
            max_bytes: self.max_decode_bytes,
        })
    }
}

/// Decode failure categories. All malformed input is reported as an error;
/// decoders must never panic or allocate unbounded pixel buffers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImageDecodeError {
    EmptyInput,
    InputTooLarge {
        len: usize,
        max: usize,
    },
    UnsupportedFormat,
    ZeroDimension {
        width: u32,
        height: u32,
    },
    DimensionTooLarge {
        width: u32,
        height: u32,
        max_dimension: u32,
    },
    PixelCountTooLarge {
        width: u32,
        height: u32,
        pixels: u64,
        max_pixels: u64,
    },
    AllocationTooLarge {
        bytes: u64,
        max_bytes: u64,
    },
    /// Limit reported by the underlying `image` decoder (e.g. PNG chunk/buffer
    /// limits or malicious metadata before our explicit dimension check).
    LimitExceeded(String),
    DecodeFailed(String),
    Io(String),
}

impl std::fmt::Display for ImageDecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ImageDecodeError::EmptyInput => write!(f, "image input is empty"),
            ImageDecodeError::InputTooLarge { len, max } => {
                write!(f, "image input is {len} bytes, exceeding limit of {max} bytes")
            }
            ImageDecodeError::UnsupportedFormat => write!(
                f,
                "unsupported image format (only PNG, JPEG, WebP and GIF are accepted)"
            ),
            ImageDecodeError::ZeroDimension { width, height } => {
                write!(f, "image has zero dimension: {width}x{height}")
            }
            ImageDecodeError::DimensionTooLarge {
                width,
                height,
                max_dimension,
            } => write!(
                f,
                "image dimensions {width}x{height} exceed maximum {max_dimension}"
            ),
            ImageDecodeError::PixelCountTooLarge {
                width,
                height,
                pixels,
                max_pixels,
            } => write!(
                f,
                "image {width}x{height} has {pixels} pixels, exceeding maximum {max_pixels}"
            ),
            ImageDecodeError::AllocationTooLarge { bytes, max_bytes } => write!(
                f,
                "image decode allocation {bytes} bytes exceeds maximum {max_bytes} bytes"
            ),
            ImageDecodeError::LimitExceeded(msg) => {
                write!(f, "image decoder limit exceeded: {msg}")
            }
            ImageDecodeError::DecodeFailed(msg) => write!(f, "image decode failed: {msg}"),
            ImageDecodeError::Io(msg) => write!(f, "image I/O error: {msg}"),
        }
    }
}

impl std::error::Error for ImageDecodeError {}

/// Decoded RGBA8 image. Pixels are straight (non-premultiplied) alpha.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodedImage {
    pub width: u32,
    pub height: u32,
    /// `width * height * 4` bytes, row-major RGBA8, straight alpha.
    pub rgba: Vec<u8>,
    pub format: ImageFormat,
    /// In-memory decoded size (`rgba.len()`); used by the cache for byte bounds.
    pub byte_len: usize,
}

impl DecodedImage {
    pub fn dimensions(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    /// Bytes ready to upload to an RGBA8 texture (straight alpha).
    pub fn texture_bytes(&self) -> &[u8] {
        &self.rgba
    }

    pub fn row_bytes(&self) -> Option<usize> {
        usize::try_from(self.width)
            .ok()
            .and_then(|w| w.checked_mul(RGBA_CHANNELS))
    }

    /// Read a straight-alpha RGBA pixel, or `None` when out of bounds.
    pub fn pixel(&self, x: u32, y: u32) -> Option<[u8; 4]> {
        if x >= self.width || y >= self.height {
            return None;
        }
        let idx = (usize::try_from(y).ok()? * usize::try_from(self.width).ok()?)
            .checked_add(usize::try_from(x).ok()?)?;
        let start = idx.checked_mul(RGBA_CHANNELS)?;
        let slice = self.rgba.get(start..start.checked_add(RGBA_CHANNELS)?)?;
        Some([slice[0], slice[1], slice[2], slice[3]])
    }
}

/// Detect a supported format from magic bytes only. Does not validate the rest
/// of the payload and returns `None` for empty/unknown/unsupported data.
pub fn detect_format(bytes: &[u8]) -> Option<ImageFormat> {
    if bytes.is_empty() {
        return None;
    }
    match image::guess_format(bytes) {
        Ok(format) => ImageFormat::from_image_format(format),
        Err(_) => None,
    }
}

/// Decode image bytes into RGBA8 using default [`DecodeLimits`].
pub fn decode_image(bytes: &[u8]) -> Result<DecodedImage, ImageDecodeError> {
    decode_image_with_limits(bytes, &DecodeLimits::default())
}

/// Decode image bytes into RGBA8 with strict limits. PNG/JPEG/WebP/GIF are
/// accepted; GIF yields its first frame. Never panics on malformed input.
pub fn decode_image_with_limits(
    bytes: &[u8],
    limits: &DecodeLimits,
) -> Result<DecodedImage, ImageDecodeError> {
    if bytes.is_empty() {
        return Err(ImageDecodeError::EmptyInput);
    }
    if bytes.len() > limits.max_input_bytes {
        return Err(ImageDecodeError::InputTooLarge {
            len: bytes.len(),
            max: limits.max_input_bytes,
        });
    }

    let detected = detect_format(bytes).ok_or(ImageDecodeError::UnsupportedFormat)?;
    let lib_format = match detected {
        ImageFormat::Png => image::ImageFormat::Png,
        ImageFormat::Jpeg => image::ImageFormat::Jpeg,
        ImageFormat::WebP => image::ImageFormat::WebP,
        ImageFormat::Gif => image::ImageFormat::Gif,
        ImageFormat::Placeholder => return Err(ImageDecodeError::UnsupportedFormat),
    };

    // Decoders operate on untrusted bytes; turn any unexpected decoder panic
    // into a normal error rather than unwinding into the renderer/FFI layer.
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        decode_with_format(bytes, lib_format, detected, limits)
    })) {
        Ok(result) => result,
        Err(_) => Err(ImageDecodeError::DecodeFailed(
            "image decoder panicked on malformed input".to_string(),
        )),
    }
}

fn decode_with_format(
    bytes: &[u8],
    lib_format: image::ImageFormat,
    format: ImageFormat,
    limits: &DecodeLimits,
) -> Result<DecodedImage, ImageDecodeError> {
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(bytes), lib_format);
    let mut lib_limits = image::Limits::default();
    // Dimension checks are performed explicitly below after header parsing so
    // that all formats yield the same specific cap error. The allocator limit
    // is passed through to decoders that honor it (notably PNG).
    lib_limits.max_image_width = None;
    lib_limits.max_image_height = None;
    lib_limits.max_alloc = Some(limits.max_decode_bytes);
    reader.limits(lib_limits);

    // Constructing the decoder parses only headers/metadata (no pixel buffer).
    let decoder = reader.into_decoder().map_err(map_image_error)?;
    let (width, height) = decoder.dimensions();
    limits.validate_dimensions(width, height)?;

    let pixels = u64::from(width) * u64::from(height);
    let raw_bytes = pixels.saturating_mul(u64::from(decoder.color_type().bytes_per_pixel()));
    if raw_bytes > limits.max_decode_bytes {
        return Err(ImageDecodeError::AllocationTooLarge {
            bytes: raw_bytes,
            max_bytes: limits.max_decode_bytes,
        });
    }
    let rgba_bytes = limits.validate_rgba_allocation(width, height)?;

    let dynamic = image::DynamicImage::from_decoder(decoder).map_err(map_image_error)?;
    if dynamic.width() != width || dynamic.height() != height {
        return Err(ImageDecodeError::DecodeFailed(format!(
            "decoder dimension mismatch: header {width}x{height}, decoded {}x{}",
            dynamic.width(),
            dynamic.height()
        )));
    }
    let rgba = dynamic.into_rgba8();
    let raw = rgba.into_raw();
    if raw.len() != rgba_bytes {
        return Err(ImageDecodeError::DecodeFailed(format!(
            "decoded RGBA length {} does not match expected {rgba_bytes}",
            raw.len()
        )));
    }
    Ok(DecodedImage {
        width,
        height,
        rgba: raw,
        format,
        byte_len: rgba_bytes,
    })
}

fn map_image_error(err: image::ImageError) -> ImageDecodeError {
    match err {
        image::ImageError::Limits(e) => ImageDecodeError::LimitExceeded(e.to_string()),
        image::ImageError::Unsupported(e) => {
            ImageDecodeError::DecodeFailed(format!("unsupported image data: {e}"))
        }
        other => ImageDecodeError::DecodeFailed(other.to_string()),
    }
}

/// Build a solid-color placeholder image (missing/broken image fallback).
/// Dimensions and allocation are validated with default [`DecodeLimits`].
pub fn placeholder_image(
    width: u32,
    height: u32,
    color: [u8; 4],
) -> Result<DecodedImage, ImageDecodeError> {
    let limits = DecodeLimits::default();
    placeholder_image_with_limits(width, height, color, &limits)
}

/// Build a solid-color placeholder image with explicit decode limits.
pub fn placeholder_image_with_limits(
    width: u32,
    height: u32,
    color: [u8; 4],
    limits: &DecodeLimits,
) -> Result<DecodedImage, ImageDecodeError> {
    let byte_len = limits.validate_rgba_allocation(width, height)?;
    let mut rgba = Vec::new();
    rgba.try_reserve_exact(byte_len)
        .map_err(|_| ImageDecodeError::AllocationTooLarge {
            bytes: byte_len as u64,
            max_bytes: limits.max_decode_bytes,
        })?;
    rgba.resize(byte_len, 0);
    for pixel in rgba.chunks_exact_mut(RGBA_CHANNELS) {
        pixel.copy_from_slice(&color);
    }
    Ok(DecodedImage {
        width,
        height,
        rgba,
        format: ImageFormat::Placeholder,
        byte_len,
    })
}

/// Stable content-addressed cache key (`sha256:<hex>`) for encoded bytes.
pub fn content_key(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    let mut key = String::with_capacity(7 + digest.len() * 2);
    key.push_str("sha256:");
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut key, "{byte:02x}");
    }
    key
}

fn lock_or_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Configuration for [`ImageCache`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImageCacheConfig {
    pub max_entries: usize,
    pub max_bytes: usize,
    pub limits: DecodeLimits,
}

impl Default for ImageCacheConfig {
    fn default() -> Self {
        Self {
            max_entries: DEFAULT_CACHE_MAX_ENTRIES,
            max_bytes: DEFAULT_CACHE_MAX_BYTES,
            limits: DecodeLimits::default(),
        }
    }
}

/// Snapshot of cache counters and current memory usage.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CacheStats {
    pub entries: usize,
    /// Current sum of `DecodedImage::byte_len` for cached entries.
    pub bytes: usize,
    pub max_entries: usize,
    pub max_bytes: usize,
    pub hits: u64,
    pub misses: u64,
    pub evictions: u64,
    pub decoded: u64,
    pub decode_failures: u64,
    pub oversized_rejections: u64,
}

struct CacheEntry {
    image: Arc<DecodedImage>,
    bytes: usize,
}

struct CacheInner {
    entries: HashMap<String, CacheEntry>,
    lru: VecDeque<String>,
    bytes: usize,
    hits: u64,
    misses: u64,
    evictions: u64,
    decoded: u64,
    decode_failures: u64,
    oversized_rejections: u64,
}

impl CacheInner {
    fn remove_lru(&mut self, key: &str) {
        if let Some(pos) = self.lru.iter().position(|k| k == key) {
            self.lru.remove(pos);
        }
    }

    fn touch_lru(&mut self, key: &str) {
        self.remove_lru(key);
        self.lru.push_back(key.to_owned());
    }
}

/// Thread-safe bounded-memory LRU image cache. Keys are caller-chosen URIs,
/// content ids, or [`content_key`] hashes. Values are shared `Arc<DecodedImage>`.
///
/// `clear()` empties entries and resets current byte usage but preserves
/// cumulative counters; call [`ImageCache::reset_stats`] to zero counters.
pub struct ImageCache {
    config: ImageCacheConfig,
    inner: Mutex<CacheInner>,
}

impl Default for ImageCache {
    fn default() -> Self {
        Self::new()
    }
}

impl ImageCache {
    /// Create a cache with default limits (256 entries / 64 MiB, default
    /// decode caps).
    pub fn new() -> Self {
        Self::with_config(ImageCacheConfig::default())
    }

    pub fn with_config(config: ImageCacheConfig) -> Self {
        Self {
            config,
            inner: Mutex::new(CacheInner {
                entries: HashMap::new(),
                lru: VecDeque::new(),
                bytes: 0,
                hits: 0,
                misses: 0,
                evictions: 0,
                decoded: 0,
                decode_failures: 0,
                oversized_rejections: 0,
            }),
        }
    }

    /// Convenience constructor with entry/byte bounds and default decode caps.
    pub fn with_limits(max_entries: usize, max_bytes: usize) -> Self {
        Self::with_config(ImageCacheConfig {
            max_entries,
            max_bytes,
            limits: DecodeLimits::default(),
        })
    }

    pub fn config(&self) -> ImageCacheConfig {
        self.config
    }

    /// Look up a cached image, updating LRU order and hit/miss counters.
    pub fn get(&self, key: &str) -> Option<Arc<DecodedImage>> {
        let mut inner = lock_or_recover(&self.inner);
        let Some(entry) = inner.entries.get(key) else {
            inner.misses += 1;
            return None;
        };
        let image = Arc::clone(&entry.image);
        inner.hits += 1;
        inner.touch_lru(key);
        Some(image)
    }

    /// Mark an existing key as most-recently-used without changing hit/miss
    /// counters. Returns `false` if the key is absent.
    pub fn touch(&self, key: &str) -> bool {
        let mut inner = lock_or_recover(&self.inner);
        if !inner.entries.contains_key(key) {
            return false;
        }
        inner.touch_lru(key);
        true
    }

    pub fn contains(&self, key: &str) -> bool {
        lock_or_recover(&self.inner).entries.contains_key(key)
    }

    /// Insert or replace an image, evicting least-recently-used entries until
    /// both entry and byte bounds hold. Returns `false` if the image alone
    /// exceeds `max_bytes` or capacity is zero (the image is not cached).
    pub fn insert(&self, key: &str, image: Arc<DecodedImage>) -> bool {
        let bytes = image.byte_len;
        let mut inner = lock_or_recover(&self.inner);

        if self.config.max_entries == 0 || self.config.max_bytes == 0 || bytes > self.config.max_bytes {
            inner.oversized_rejections += 1;
            return false;
        }

        if let Some(previous) = inner.entries.remove(key) {
            inner.bytes = inner.bytes.saturating_sub(previous.bytes);
            inner.remove_lru(key);
        }

        inner.bytes = inner.bytes.saturating_add(bytes);
        inner.entries.insert(
            key.to_owned(),
            CacheEntry {
                image,
                bytes,
            },
        );
        inner.lru.push_back(key.to_owned());

        while inner.entries.len() > self.config.max_entries || inner.bytes > self.config.max_bytes {
            let Some(oldest) = inner.lru.pop_front() else {
                break;
            };
            if let Some(removed) = inner.entries.remove(&oldest) {
                inner.bytes = inner.bytes.saturating_sub(removed.bytes);
                inner.evictions += 1;
            }
        }
        true
    }

    /// Decode and cache bytes for `key`; a cache hit skips decoding. Returns the
    /// decoded image even if it is too large to cache. Failed decodes are not
    /// cached. Concurrent misses for the same key may decode redundantly (no
    /// in-flight dedupe).
    pub fn decode_and_cache(
        &self,
        key: &str,
        bytes: &[u8],
    ) -> Result<Arc<DecodedImage>, ImageDecodeError> {
        if let Some(hit) = self.get(key) {
            return Ok(hit);
        }
        match decode_image_with_limits(bytes, &self.config.limits) {
            Ok(image) => {
                {
                    let mut inner = lock_or_recover(&self.inner);
                    inner.decoded += 1;
                }
                let image = Arc::new(image);
                self.insert(key, Arc::clone(&image));
                Ok(image)
            }
            Err(err) => {
                let mut inner = lock_or_recover(&self.inner);
                inner.decode_failures += 1;
                Err(err)
            }
        }
    }

    /// Synthesize and cache a solid-color placeholder for a missing/failed
    /// image request.
    pub fn insert_placeholder(
        &self,
        key: &str,
        width: u32,
        height: u32,
        color: [u8; 4],
    ) -> Result<Arc<DecodedImage>, ImageDecodeError> {
        let image = Arc::new(placeholder_image_with_limits(
            width,
            height,
            color,
            &self.config.limits,
        )?);
        self.insert(key, Arc::clone(&image));
        Ok(image)
    }

    /// Remove one entry, releasing its memory (not counted as an eviction).
    pub fn remove(&self, key: &str) -> Option<Arc<DecodedImage>> {
        let mut inner = lock_or_recover(&self.inner);
        let removed = inner.entries.remove(key)?;
        inner.bytes = inner.bytes.saturating_sub(removed.bytes);
        inner.remove_lru(key);
        Some(removed.image)
    }

    /// Alias for [`ImageCache::remove`], for URL/revision invalidation.
    pub fn invalidate(&self, key: &str) -> Option<Arc<DecodedImage>> {
        self.remove(key)
    }

    /// Remove all cached entries and reset current bytes to zero. Cumulative
    /// counters are preserved.
    pub fn clear(&self) {
        let mut inner = lock_or_recover(&self.inner);
        inner.entries.clear();
        inner.lru.clear();
        inner.bytes = 0;
    }

    /// Zero cumulative hit/miss/eviction/decode counters (entries are kept).
    pub fn reset_stats(&self) {
        let mut inner = lock_or_recover(&self.inner);
        inner.hits = 0;
        inner.misses = 0;
        inner.evictions = 0;
        inner.decoded = 0;
        inner.decode_failures = 0;
        inner.oversized_rejections = 0;
    }

    pub fn stats(&self) -> CacheStats {
        let inner = lock_or_recover(&self.inner);
        CacheStats {
            entries: inner.entries.len(),
            bytes: inner.bytes,
            max_entries: self.config.max_entries,
            max_bytes: self.config.max_bytes,
            hits: inner.hits,
            misses: inner.misses,
            evictions: inner.evictions,
            decoded: inner.decoded,
            decode_failures: inner.decode_failures,
            oversized_rejections: inner.oversized_rejections,
        }
    }

    pub fn len(&self) -> usize {
        lock_or_recover(&self.inner).entries.len()
    }

    pub fn is_empty(&self) -> bool {
        lock_or_recover(&self.inner).entries.is_empty()
    }

    pub fn bytes(&self) -> usize {
        lock_or_recover(&self.inner).bytes
    }
}

#[cfg(test)]
impl ImageCache {
    /// Test-only file loader. Reads at most `max_input_bytes` via metadata
    /// pre-check, then decodes/caches the contents.
    pub fn load_from_file(
        &self,
        key: &str,
        path: &Path,
    ) -> Result<Arc<DecodedImage>, ImageDecodeError> {
        let metadata = std::fs::metadata(path)
            .map_err(|e| ImageDecodeError::Io(format!("{}: {e}", path.display())))?;
        let max = self.config.limits.max_input_bytes;
        if metadata.len() > max as u64 {
            return Err(ImageDecodeError::InputTooLarge {
                len: usize::try_from(metadata.len()).unwrap_or(usize::MAX),
                max,
            });
        }
        let bytes = std::fs::read(path)
            .map_err(|e| ImageDecodeError::Io(format!("{}: {e}", path.display())))?;
        if bytes.len() > max {
            return Err(ImageDecodeError::InputTooLarge {
                len: bytes.len(),
                max,
            });
        }
        self.decode_and_cache(key, &bytes)
    }
}

/// Renderer-facing decoded image handle: stable `u64` resource ID plus RGBA8
/// texture bytes ready for upload.
#[derive(Debug, Clone)]
pub struct ImageResource {
    /// Stable ID for this URI/resource table entry (monotonic, never reused).
    pub id: u64,
    pub key: String,
    pub revision: u64,
    pub image: Arc<DecodedImage>,
}

impl ImageResource {
    pub fn width(&self) -> u32 {
        self.image.width
    }

    pub fn height(&self) -> u32 {
        self.image.height
    }

    pub fn format(&self) -> ImageFormat {
        self.image.format
    }

    pub fn byte_len(&self) -> usize {
        self.image.byte_len
    }

    /// Straight-alpha RGBA8 bytes ready to upload to a GPU texture.
    pub fn texture_bytes(&self) -> &[u8] {
        &self.image.rgba
    }

    /// Bridge to the engine renderer resource identifier.
    pub fn renderer_resource_id(&self) -> crate::renderer::ResourceId {
        crate::renderer::ResourceId(self.id)
    }

    /// Texture description suitable for `Renderer::create_texture`.
    pub fn texture_desc(&self) -> crate::renderer::TextureDesc {
        crate::renderer::TextureDesc {
            width: self.image.width,
            height: self.image.height,
            label: format!("image:{}", self.key),
        }
    }
}

struct ResourceTableInner {
    resources: HashMap<String, ImageResource>,
    next_id: u64,
}

/// Thread-safe URI/URL-keyed table assigning stable monotonically increasing
/// `u64` IDs to images. Resolving an existing key keeps its ID and updates the
/// revision/image in place (callers compare `revision` to decide whether to
/// re-upload via `Renderer::update_texture`). Removing/invalidating an entry
/// frees the key; IDs are never reused.
pub struct ImageResourceTable {
    inner: Mutex<ResourceTableInner>,
}

impl Default for ImageResourceTable {
    fn default() -> Self {
        Self::new()
    }
}

impl ImageResourceTable {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(ResourceTableInner {
                resources: HashMap::new(),
                next_id: 1,
            }),
        }
    }

    /// Resolve `key` to a stable resource ID, storing/updating the image and
    /// revision. Same key always returns the same ID until invalidated.
    pub fn resolve(&self, key: &str, revision: u64, image: Arc<DecodedImage>) -> ImageResource {
        let mut inner = lock_or_recover(&self.inner);
        if let Some(existing) = inner.resources.get_mut(key) {
            existing.revision = revision;
            existing.image = image;
            return existing.clone();
        }
        let id = inner.next_id;
        inner.next_id = next_id_after(id);
        let resource = ImageResource {
            id,
            key: key.to_owned(),
            revision,
            image,
        };
        inner.resources.insert(key.to_owned(), resource.clone());
        resource
    }

    pub fn get(&self, key: &str) -> Option<ImageResource> {
        lock_or_recover(&self.inner).resources.get(key).cloned()
    }

    pub fn remove(&self, key: &str) -> Option<ImageResource> {
        lock_or_recover(&self.inner).resources.remove(key)
    }

    /// Remove a resource by URL/key.
    pub fn invalidate(&self, key: &str) -> Option<ImageResource> {
        self.remove(key)
    }

    /// Remove `key` only when its stored revision is at or before `revision`
    /// (stale invalidation); newer revisions are preserved.
    pub fn invalidate_revision(&self, key: &str, revision: u64) -> Option<ImageResource> {
        let mut inner = lock_or_recover(&self.inner);
        let should_remove = inner
            .resources
            .get(key)
            .is_some_and(|resource| resource.revision <= revision);
        if should_remove {
            inner.resources.remove(key)
        } else {
            None
        }
    }

    pub fn clear(&self) {
        lock_or_recover(&self.inner).resources.clear();
    }

    pub fn len(&self) -> usize {
        lock_or_recover(&self.inner).resources.len()
    }

    pub fn is_empty(&self) -> bool {
        lock_or_recover(&self.inner).resources.is_empty()
    }
}

fn next_id_after(id: u64) -> u64 {
    let next = id.wrapping_add(1);
    if next == 0 {
        1
    } else {
        next
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{DynamicImage, Frame, ImageFormat as LibFormat, RgbImage, RgbaImage};
    use std::io::Cursor;
    use std::sync::Arc;
    use std::thread;

    fn pattern_rgba(width: u32, height: u32, with_alpha: bool) -> Vec<u8> {
        let mut pixels = Vec::with_capacity((width * height * 4) as usize);
        for y in 0..height {
            for x in 0..width {
                let checker = ((x / 2) + (y / 2)) % 2 == 0;
                let (r, g, b, a) = if checker {
                    (255, 0, 0, if with_alpha { 255 } else { 255 })
                } else {
                    (0, 0, 255, if with_alpha { 128 } else { 255 })
                };
                pixels.extend_from_slice(&[r, g, b, a]);
            }
        }
        pixels
    }

    fn encode_fixture(format: ImageFormat, width: u32, height: u32) -> Vec<u8> {
        let with_alpha = matches!(format, ImageFormat::Png | ImageFormat::WebP);
        let rgba = pattern_rgba(width, height, with_alpha);
        let (dynamic, lib_format) = match format {
            ImageFormat::Jpeg => (
                DynamicImage::ImageRgb8(
                    RgbImage::from_raw(width, height, rgba_to_rgb(&rgba, width, height))
                        .expect("rgb buffer"),
                ),
                LibFormat::Jpeg,
            ),
            ImageFormat::Png => (
                DynamicImage::ImageRgba8(
                    RgbaImage::from_raw(width, height, rgba).expect("rgba buffer"),
                ),
                LibFormat::Png,
            ),
            ImageFormat::WebP => (
                DynamicImage::ImageRgba8(
                    RgbaImage::from_raw(width, height, rgba).expect("rgba buffer"),
                ),
                LibFormat::WebP,
            ),
            ImageFormat::Gif => (
                DynamicImage::ImageRgb8(
                    RgbImage::from_raw(width, height, rgba_to_rgb(&rgba, width, height))
                        .expect("rgb buffer"),
                ),
                LibFormat::Gif,
            ),
            ImageFormat::Placeholder => panic!("placeholder cannot be encoded"),
        };
        let mut cursor = Cursor::new(Vec::new());
        dynamic
            .write_to(&mut cursor, lib_format)
            .expect("encode fixture");
        cursor.into_inner()
    }

    fn rgba_to_rgb(rgba: &[u8], width: u32, height: u32) -> Vec<u8> {
        let mut rgb = Vec::with_capacity((width * height * 3) as usize);
        for pixel in rgba.chunks_exact(4) {
            rgb.extend_from_slice(&pixel[..3]);
        }
        rgb
    }

    fn encode_solid_png(width: u32, height: u32, color: [u8; 4]) -> Vec<u8> {
        let mut rgba = Vec::with_capacity((width * height * 4) as usize);
        for _ in 0..(width * height) {
            rgba.extend_from_slice(&color);
        }
        let dynamic = DynamicImage::ImageRgba8(
            RgbaImage::from_raw(width, height, rgba).expect("rgba buffer"),
        );
        let mut cursor = Cursor::new(Vec::new());
        dynamic
            .write_to(&mut cursor, LibFormat::Png)
            .expect("encode png");
        cursor.into_inner()
    }

    fn encode_animated_gif(first: [u8; 4], second: [u8; 4]) -> Vec<u8> {
        let frame = |color: [u8; 4]| {
            let mut rgba = Vec::with_capacity(2 * 2 * 4);
            for _ in 0..4 {
                rgba.extend_from_slice(&color);
            }
            Frame::new(RgbaImage::from_raw(2, 2, rgba).expect("rgba frame"))
        };
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut encoder = image::codecs::gif::GifEncoder::new(&mut cursor);
            encoder
                .encode_frames([frame(first), frame(second)])
                .expect("encode animated gif");
        }
        cursor.into_inner()
    }

    #[test]
    fn decode_png_preserves_straight_rgba() {
        let bytes = encode_fixture(ImageFormat::Png, 4, 4);
        assert_eq!(detect_format(&bytes), Some(ImageFormat::Png));
        let decoded = decode_image(&bytes).expect("decode png");
        assert_eq!(decoded.format, ImageFormat::Png);
        assert_eq!(decoded.format.as_str(), "png");
        assert_eq!(decoded.format.mime_type(), "image/png");
        assert_eq!(decoded.dimensions(), (4, 4));
        assert_eq!(decoded.width, 4);
        assert_eq!(decoded.height, 4);
        assert_eq!(decoded.byte_len, 4 * 4 * 4);
        assert_eq!(decoded.rgba.len(), decoded.byte_len);
        assert_eq!(decoded.texture_bytes(), decoded.rgba.as_slice());
        assert!(!RGBA_IS_PREMULTIPLIED);
        // Straight-alpha pixel (0, 0, 255, 128) must not be multiplied by alpha.
        assert_eq!(decoded.pixel(0, 0), Some([255, 0, 0, 255]));
        assert_eq!(decoded.pixel(2, 0), Some([0, 0, 255, 128]));
        assert_eq!(decoded.pixel(4, 0), None);
        assert_eq!(decoded.row_bytes(), Some(16));
    }

    #[test]
    fn decode_jpeg_lossy_basic() {
        let bytes = encode_fixture(ImageFormat::Jpeg, 16, 16);
        assert_eq!(detect_format(&bytes), Some(ImageFormat::Jpeg));
        let decoded = decode_image(&bytes).expect("decode jpeg");
        assert_eq!(decoded.format, ImageFormat::Jpeg);
        assert_eq!(decoded.format.mime_type(), "image/jpeg");
        assert_eq!(decoded.dimensions(), (16, 16));
        assert_eq!(decoded.byte_len, 16 * 16 * 4);
        // JPEG has no alpha; conversion must produce opaque RGBA8.
        assert!(decoded.rgba.chunks_exact(4).all(|px| px[3] == 255));
        // Lossy red-ish pixel within tolerance of (255, 0, 0).
        let first = decoded.pixel(0, 0).expect("pixel");
        assert!(first[0] > 200 && first[1] < 60 && first[2] < 60, "{first:?}");
    }

    #[test]
    fn decode_webp_lossless_basic() {
        let bytes = encode_fixture(ImageFormat::WebP, 4, 4);
        assert_eq!(detect_format(&bytes), Some(ImageFormat::WebP));
        let decoded = decode_image(&bytes).expect("decode webp");
        assert_eq!(decoded.format, ImageFormat::WebP);
        assert_eq!(decoded.format.mime_type(), "image/webp");
        assert_eq!(decoded.dimensions(), (4, 4));
        assert_eq!(decoded.byte_len, 64);
        assert_eq!(decoded.pixel(0, 0), Some([255, 0, 0, 255]));
        assert_eq!(decoded.pixel(2, 0), Some([0, 0, 255, 128]));
    }

    #[test]
    fn decode_gif_first_frame() {
        // 4x2 pattern: two red pixels then two blue pixels per row.
        let bytes = encode_fixture(ImageFormat::Gif, 4, 2);
        assert_eq!(detect_format(&bytes), Some(ImageFormat::Gif));
        let decoded = decode_image(&bytes).expect("decode gif");
        assert_eq!(decoded.format, ImageFormat::Gif);
        assert_eq!(decoded.format.mime_type(), "image/gif");
        assert_eq!(decoded.dimensions(), (4, 2));
        assert_eq!(decoded.byte_len, 32);
        assert_eq!(decoded.pixel(0, 0), Some([255, 0, 0, 255]));
        assert_eq!(decoded.pixel(2, 0), Some([0, 0, 255, 255]));

        // Multi-frame GIF must decode its first frame only.
        let animated = encode_animated_gif([255, 0, 0, 255], [0, 255, 0, 255]);
        let first = decode_image(&animated).expect("decode animated gif");
        assert_eq!(first.dimensions(), (2, 2));
        assert_eq!(first.pixel(0, 0), Some([255, 0, 0, 255]));
    }

    #[test]
    fn detect_format_handles_each_and_rejects_unknown() {
        assert_eq!(
            detect_format(&encode_fixture(ImageFormat::Png, 2, 2)),
            Some(ImageFormat::Png)
        );
        assert_eq!(
            detect_format(&encode_fixture(ImageFormat::Jpeg, 8, 8)),
            Some(ImageFormat::Jpeg)
        );
        assert_eq!(
            detect_format(&encode_fixture(ImageFormat::WebP, 2, 2)),
            Some(ImageFormat::WebP)
        );
        assert_eq!(
            detect_format(&encode_fixture(ImageFormat::Gif, 2, 2)),
            Some(ImageFormat::Gif)
        );
        assert_eq!(detect_format(&[]), None);
        assert_eq!(detect_format(b"not an image"), None);
        assert_eq!(detect_format(b"BM\x00\x00\x00\x00"), None);
        assert_eq!(detect_format(b"<svg xmlns=\"http://www.w3.org/2000/svg\"/>"), None);
    }

    #[test]
    fn reject_empty_garbage_and_unsupported() {
        assert_eq!(decode_image(&[]), Err(ImageDecodeError::EmptyInput));
        assert_eq!(
            decode_image(b"this is definitely not an image"),
            Err(ImageDecodeError::UnsupportedFormat)
        );
        // Known magic for an unsupported format (BMP) and SVG markup.
        let bmp = b"BM\x36\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00\x28\x00\x00\x00";
        assert_eq!(decode_image(bmp), Err(ImageDecodeError::UnsupportedFormat));
        let svg = b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"/>";
        assert_eq!(decode_image(svg), Err(ImageDecodeError::UnsupportedFormat));
    }

    #[test]
    fn reject_truncated_inputs_without_panicking() {
        for format in [
            ImageFormat::Png,
            ImageFormat::Jpeg,
            ImageFormat::WebP,
            ImageFormat::Gif,
        ] {
            let bytes = encode_fixture(format, 8, 8);
            assert!(bytes.len() > 16, "{format:?} fixture too small");
            let cut = bytes.len() / 2;
            let result = std::panic::catch_unwind(|| decode_image(&bytes[..cut]));
            assert!(result.is_ok(), "{format:?} truncated decode panicked");
            assert!(result.unwrap().is_err(), "{format:?} truncated data decoded");
        }
    }

    #[test]
    fn reject_input_byte_cap() {
        let bytes = encode_fixture(ImageFormat::Png, 4, 4);
        let limits = DecodeLimits {
            max_input_bytes: bytes.len() - 1,
            ..DecodeLimits::default()
        };
        let err = decode_image_with_limits(&bytes, &limits).unwrap_err();
        assert_eq!(
            err,
            ImageDecodeError::InputTooLarge {
                len: bytes.len(),
                max: bytes.len() - 1
            }
        );
        // Exact size passes the input cap and decodes.
        let exact = DecodeLimits {
            max_input_bytes: bytes.len(),
            ..DecodeLimits::default()
        };
        assert!(decode_image_with_limits(&bytes, &exact).is_ok());
    }

    #[test]
    fn reject_dimension_cap() {
        let limits = DecodeLimits {
            max_dimension: 2,
            ..DecodeLimits::default()
        };
        let bytes = encode_fixture(ImageFormat::Png, 4, 4);
        assert_eq!(
            decode_image_with_limits(&bytes, &limits).unwrap_err(),
            ImageDecodeError::DimensionTooLarge {
                width: 4,
                height: 4,
                max_dimension: 2
            }
        );

        // Default cap rejects a 8193px-wide (1px tall) PNG.
        assert_eq!(DecodeLimits::default().max_dimension, 8192);
        let wide = encode_solid_png(8193, 1, [1, 2, 3, 255]);
        assert_eq!(
            decode_image(&wide).unwrap_err(),
            ImageDecodeError::DimensionTooLarge {
                width: 8193,
                height: 1,
                max_dimension: 8192
            }
        );
        // Exactly at the configured dimension cap is accepted.
        let ok_limits = DecodeLimits {
            max_dimension: 4,
            ..DecodeLimits::default()
        };
        assert_eq!(
            decode_image_with_limits(&bytes, &ok_limits)
                .unwrap()
                .dimensions(),
            (4, 4)
        );
    }

    #[test]
    fn reject_pixel_count_and_decode_allocation_caps() {
        let bytes = encode_fixture(ImageFormat::Png, 32, 32);
        let pixel_limits = DecodeLimits {
            max_pixels: 1023,
            ..DecodeLimits::default()
        };
        assert_eq!(
            decode_image_with_limits(&bytes, &pixel_limits).unwrap_err(),
            ImageDecodeError::PixelCountTooLarge {
                width: 32,
                height: 32,
                pixels: 1024,
                max_pixels: 1023
            }
        );

        let alloc_limits = DecodeLimits {
            max_decode_bytes: 1024,
            ..DecodeLimits::default()
        };
        let err = decode_image_with_limits(&bytes, &alloc_limits).unwrap_err();
        assert!(
            matches!(err, ImageDecodeError::AllocationTooLarge { max_bytes: 1024, .. }),
            "unexpected error: {err:?}"
        );
        assert_eq!(
            decode_image_with_limits(
                &bytes,
                &DecodeLimits {
                    max_decode_bytes: 32 * 32 * 4,
                    ..DecodeLimits::default()
                }
            )
            .unwrap()
            .byte_len,
            32 * 32 * 4
        );
    }

    #[test]
    fn zero_dimensions_rejected() {
        let limits = DecodeLimits::default();
        assert_eq!(
            limits.validate_dimensions(0, 4),
            Err(ImageDecodeError::ZeroDimension {
                width: 0,
                height: 4
            })
        );
        assert_eq!(
            limits.validate_dimensions(4, 0),
            Err(ImageDecodeError::ZeroDimension {
                width: 4,
                height: 0
            })
        );
        assert_eq!(
            placeholder_image(0, 4, MISSING_IMAGE_COLOR).unwrap_err(),
            ImageDecodeError::ZeroDimension {
                width: 0,
                height: 4
            }
        );
        // Crafted GIF with zero logical screen dimensions must fail safely.
        let zero_gif = b"GIF89a\x00\x00\x00\x00\x00\x00\x00\x3b";
        let result = std::panic::catch_unwind(|| decode_image(zero_gif));
        assert!(result.is_ok());
        assert!(result.unwrap().is_err());
    }

    #[test]
    fn malformed_inputs_never_panic() {
        let png = encode_fixture(ImageFormat::Png, 4, 4);
        let jpeg = encode_fixture(ImageFormat::Jpeg, 8, 8);
        let webp = encode_fixture(ImageFormat::WebP, 4, 4);
        let gif = encode_fixture(ImageFormat::Gif, 2, 2);
        let cases: Vec<Vec<u8>> = vec![
            b"\x89PNG\r\n\x1a\n".to_vec(),
            b"\x89PNG\r\n\x1a\n\xff\xff\xff\xffgarbage".to_vec(),
            b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00".to_vec(),
            b"RIFF\x10\x00\x00\x00WEBPVP8 ".to_vec(),
            b"GIF89a\x01\x00\x01\x00\x00\x00\x00;".to_vec(),
            vec![0u8; 64],
            vec![0xffu8; 256],
            png[..20].to_vec(),
            jpeg[..32].to_vec(),
            webp[..24].to_vec(),
            gif[..10].to_vec(),
            {
                let mut bytes = png.clone();
                // Flip bytes in the IDAT payload to corrupt compressed data.
                if bytes.len() > 40 {
                    let end = bytes.len().min(52);
                    for b in &mut bytes[40..end] {
                        *b ^= 0xA5;
                    }
                }
                bytes
            },
        ];
        for (index, case) in cases.iter().enumerate() {
            let result = std::panic::catch_unwind(|| decode_image(case));
            assert!(result.is_ok(), "case {index} panicked");
            assert!(result.unwrap().is_err(), "case {index} unexpectedly decoded");
        }
    }

    #[test]
    fn placeholder_image_is_solid_and_bounded() {
        let color = [0x11, 0x22, 0x33, 0x80];
        let placeholder = placeholder_image(3, 2, color).expect("placeholder");
        assert_eq!(placeholder.format, ImageFormat::Placeholder);
        assert_eq!(placeholder.dimensions(), (3, 2));
        assert_eq!(placeholder.byte_len, 3 * 2 * 4);
        for y in 0..2 {
            for x in 0..3 {
                assert_eq!(placeholder.pixel(x, y), Some(color));
            }
        }
        let limits = DecodeLimits {
            max_dimension: 2,
            ..DecodeLimits::default()
        };
        assert!(matches!(
            placeholder_image_with_limits(3, 2, color, &limits),
            Err(ImageDecodeError::DimensionTooLarge { .. })
        ));
        let large = placeholder_image(8192, 8192, MISSING_IMAGE_COLOR);
        assert!(matches!(
            large,
            Err(ImageDecodeError::PixelCountTooLarge { .. })
                | Err(ImageDecodeError::AllocationTooLarge { .. })
        ));
    }

    #[test]
    fn content_key_is_deterministic() {
        let a = content_key(b"same bytes");
        let b = content_key(b"same bytes");
        let c = content_key(b"different bytes");
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert!(a.starts_with("sha256:"));
        assert_eq!(a.len(), 7 + 64);
    }

    #[test]
    fn cache_lru_order_hits_misses_and_evictions() {
        let cache = ImageCache::with_limits(2, 1024 * 1024);
        let make = |v: [u8; 4]| Arc::new(placeholder_image(2, 2, v).unwrap());
        assert!(cache.insert("a", make([1, 0, 0, 255])));
        assert!(cache.insert("b", make([2, 0, 0, 255])));
        // Touch "a" so "b" becomes the least-recently-used entry.
        assert!(cache.get("a").is_some());
        assert!(cache.touch("a"));
        assert!(!cache.touch("missing"));
        assert!(cache.insert("c", make([3, 0, 0, 255])));

        assert!(cache.get("a").is_some());
        assert!(cache.get("c").is_some());
        assert!(cache.get("b").is_none());
        let stats = cache.stats();
        assert_eq!(stats.entries, 2);
        assert_eq!(stats.max_entries, 2);
        assert_eq!(stats.bytes, 2 * 16);
        assert_eq!(stats.evictions, 1);
        assert_eq!(stats.hits, 3); // a, a, c (b lookup below not yet)
        assert_eq!(stats.misses, 1);
        assert!(cache.get("b").is_none());
        assert_eq!(cache.stats().misses, 2);

        // Replacing an existing key does not change entry count or leak bytes.
        assert!(cache.insert("a", make([9, 9, 9, 255])));
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.bytes(), 32);
        assert_eq!(
            cache.get("a").unwrap().pixel(0, 0),
            Some([9, 9, 9, 255])
        );
    }

    #[test]
    fn cache_byte_cap_and_oversized_rejection() {
        let cache = ImageCache::with_limits(10, 128);
        let small = Arc::new(placeholder_image(4, 4, [1, 2, 3, 255]).unwrap()); // 64 bytes
        let big = Arc::new(placeholder_image(8, 8, [1, 2, 3, 255]).unwrap()); // 256 bytes
        assert_eq!(small.byte_len, 64);
        assert_eq!(big.byte_len, 256);

        assert!(cache.insert("a", Arc::clone(&small)));
        assert!(cache.insert("b", Arc::clone(&small)));
        assert_eq!(cache.bytes(), 128);
        // Third 64-byte entry evicts the LRU ("a").
        assert!(cache.insert("c", Arc::clone(&small)));
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.bytes(), 128);
        assert_eq!(cache.stats().evictions, 1);
        assert!(cache.get("a").is_none());

        // Single image larger than the byte budget is rejected, not stored.
        assert!(!cache.insert("big", Arc::clone(&big)));
        assert!(!cache.contains("big"));
        assert_eq!(cache.bytes(), 128);
        assert_eq!(cache.stats().oversized_rejections, 1);

        // Zero-capacity cache rejects everything safely.
        let zero = ImageCache::with_limits(0, 0);
        assert!(!zero.insert("a", small));
        assert_eq!(zero.stats().oversized_rejections, 1);
    }

    #[test]
    fn cache_remove_clear_and_reset_stats() {
        let cache = ImageCache::new();
        let a = Arc::new(placeholder_image(2, 2, [1, 2, 3, 255]).unwrap());
        let b = Arc::new(placeholder_image(2, 2, [4, 5, 6, 255]).unwrap());
        cache.insert("a", Arc::clone(&a));
        cache.insert("b", Arc::clone(&b));
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.bytes(), 32);

        let removed = cache.remove("a").expect("removed");
        assert_eq!(removed.byte_len, a.byte_len);
        assert_eq!(cache.len(), 1);
        assert_eq!(cache.bytes(), 16);
        assert!(cache.remove("a").is_none());

        cache.insert("a", a);
        assert!(cache.invalidate("a").is_some());
        assert!(!cache.contains("a"));

        // Evicting everything on clear leaves counters intact.
        cache.get("b");
        cache.get("missing");
        cache.clear();
        assert!(cache.is_empty());
        assert_eq!(cache.bytes(), 0);
        let stats = cache.stats();
        assert_eq!(stats.entries, 0);
        assert_eq!(stats.bytes, 0);
        assert_eq!(stats.hits, 1);
        assert_eq!(stats.misses, 1);
        cache.reset_stats();
        let reset = cache.stats();
        assert_eq!(reset.hits, 0);
        assert_eq!(reset.misses, 0);
        assert_eq!(reset.evictions, 0);
    }

    #[test]
    fn decode_and_cache_tracks_decodes_hits_and_failures() {
        let cache = ImageCache::new();
        let bytes = encode_fixture(ImageFormat::Png, 4, 4);
        let key = content_key(&bytes);

        let first = cache.decode_and_cache(&key, &bytes).expect("first decode");
        assert_eq!(first.width, 4);
        let second = cache.decode_and_cache(&key, &bytes).expect("cached decode");
        assert!(Arc::ptr_eq(&first, &second));
        let stats = cache.stats();
        assert_eq!(stats.decoded, 1);
        assert_eq!(stats.misses, 1);
        assert_eq!(stats.hits, 1);
        assert_eq!(stats.decode_failures, 0);
        assert_eq!(stats.entries, 1);
        assert_eq!(stats.bytes, 64);

        let err = cache
            .decode_and_cache("bad", b"not an image")
            .unwrap_err();
        assert_eq!(err, ImageDecodeError::UnsupportedFormat);
        assert_eq!(cache.stats().decode_failures, 1);
        assert!(!cache.contains("bad"));

        // Invalidation forces a fresh decode on the next call.
        assert!(cache.invalidate(&key).is_some());
        let third = cache.decode_and_cache(&key, &bytes).expect("re-decode");
        assert!(!Arc::ptr_eq(&first, &third));
        assert_eq!(cache.stats().decoded, 2);

        // Image larger than cache budget still decodes and is returned.
        let tiny = ImageCache::with_limits(4, 1);
        let value = tiny
            .decode_and_cache("large-for-cache", &bytes)
            .expect("decode succeeds even if not cached");
        assert_eq!(value.byte_len, 64);
        assert!(!tiny.contains("large-for-cache"));
        assert_eq!(tiny.stats().oversized_rejections, 1);

        // Placeholder insertion is cacheable and reusable as missing state.
        let placeholder = cache
            .insert_placeholder("missing.png", 2, 2, MISSING_IMAGE_COLOR)
            .expect("placeholder");
        assert_eq!(placeholder.format, ImageFormat::Placeholder);
        assert!(cache.contains("missing.png"));
    }

    #[test]
    fn cache_load_from_file_is_bounded() {
        let bytes = encode_fixture(ImageFormat::Png, 4, 4);
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "rust_browser_image_cache_{}_{}.png",
            std::process::id(),
            unique
        ));
        std::fs::write(&path, &bytes).expect("write fixture");

        let cache = ImageCache::new();
        let decoded = cache.load_from_file("file:///fixture.png", &path).expect("load");
        assert_eq!(decoded.dimensions(), (4, 4));
        assert!(cache.load_from_file("file:///fixture.png", &path).is_ok());
        assert_eq!(cache.stats().hits, 1);

        let strict = ImageCache::with_config(ImageCacheConfig {
            max_entries: 4,
            max_bytes: 1024 * 1024,
            limits: DecodeLimits {
                max_input_bytes: 8,
                ..DecodeLimits::default()
            },
        });
        assert!(matches!(
            strict.load_from_file("too-big", &path),
            Err(ImageDecodeError::InputTooLarge { .. })
        ));
        assert!(matches!(
            cache.load_from_file("missing", &path.with_extension("does-not-exist")),
            Err(ImageDecodeError::Io(_))
        ));

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn resource_table_ids_are_stable_and_never_reused() {
        let table = ImageResourceTable::new();
        assert!(table.is_empty());
        let image_v1 = Arc::new(placeholder_image(2, 2, [10, 20, 30, 255]).unwrap());
        let image_v2 = Arc::new(placeholder_image(4, 4, [40, 50, 60, 255]).unwrap());

        let first = table.resolve("https://example.test/a.png", 1, Arc::clone(&image_v1));
        assert_eq!(first.id, 1);
        assert_eq!(first.key, "https://example.test/a.png");
        assert_eq!(first.revision, 1);
        assert_eq!(first.width(), 2);
        assert_eq!(first.height(), 2);
        assert_eq!(first.format(), ImageFormat::Placeholder);
        assert_eq!(first.texture_bytes(), image_v1.rgba.as_slice());
        assert_eq!(first.renderer_resource_id(), crate::renderer::ResourceId(1));
        let desc = first.texture_desc();
        assert_eq!((desc.width, desc.height), (2, 2));
        assert!(desc.label.contains("a.png"));

        // Same key/revision returns the same ID and pointer.
        let again = table.resolve("https://example.test/a.png", 1, Arc::clone(&image_v1));
        assert_eq!(again.id, first.id);
        assert!(Arc::ptr_eq(&again.image, &image_v1));

        // Revision bump updates bytes in place but keeps the stable ID.
        let updated = table.resolve("https://example.test/a.png", 2, Arc::clone(&image_v2));
        assert_eq!(updated.id, first.id);
        assert_eq!(updated.revision, 2);
        assert_eq!(updated.texture_bytes().len(), 64);
        assert!(Arc::ptr_eq(&table.get("https://example.test/a.png").unwrap().image, &image_v2));

        // A different key gets a distinct monotonically increasing ID.
        let other = table.resolve("https://example.test/b.png", 1, Arc::clone(&image_v1));
        assert_eq!(other.id, 2);
        assert_ne!(other.id, first.id);
        assert_eq!(table.len(), 2);

        // Stale revision invalidation leaves newer revisions untouched.
        assert!(table.invalidate_revision("https://example.test/a.png", 1).is_none());
        // Current revision invalidation removes it.
        let removed = table
            .invalidate_revision("https://example.test/a.png", 2)
            .expect("removed stale/current resource");
        assert_eq!(removed.id, first.id);
        assert!(table.get("https://example.test/a.png").is_none());

        // Resolving the same URL after invalidation allocates a fresh ID.
        let recreated = table.resolve("https://example.test/a.png", 3, Arc::clone(&image_v2));
        assert_eq!(recreated.id, 3);
        assert_eq!(recreated.revision, 3);

        assert!(table.invalidate("https://example.test/b.png").is_some());
        assert_eq!(table.len(), 1);
        table.clear();
        assert!(table.is_empty());
    }

    #[test]
    fn concurrent_decode_and_cache_is_bounded_and_thread_safe() {
        let fixtures: Vec<(&str, Vec<u8>)> = vec![
            ("png", encode_fixture(ImageFormat::Png, 4, 4)),
            ("jpeg", encode_fixture(ImageFormat::Jpeg, 8, 8)),
            ("webp", encode_fixture(ImageFormat::WebP, 4, 4)),
            ("gif", encode_fixture(ImageFormat::Gif, 2, 2)),
        ];
        let fixtures = Arc::new(fixtures);
        let cache = Arc::new(ImageCache::with_config(ImageCacheConfig {
            max_entries: 8,
            max_bytes: 1024 * 1024,
            limits: DecodeLimits::default(),
        }));

        let mut handles = Vec::new();
        for thread_id in 0..8 {
            let cache = Arc::clone(&cache);
            let fixtures = Arc::clone(&fixtures);
            handles.push(thread::spawn(move || {
                for round in 0..4 {
                    for (name, bytes) in fixtures.iter() {
                        let key = format!("thread-{thread_id}-round-{round}-{name}");
                        let decoded = cache.decode_and_cache(&key, bytes).expect("decode");
                        assert!(decoded.width >= 2);
                        assert_eq!(decoded.byte_len % 4, 0);
                        // Pure decoding concurrently must be deterministic too.
                        let pure = decode_image(bytes).expect("pure decode");
                        assert_eq!(pure.dimensions(), decoded.dimensions());
                        assert_eq!(pure.rgba, decoded.rgba);
                    }
                }
            }));
        }
        for handle in handles {
            handle.join().expect("thread join");
        }

        let stats = cache.stats();
        assert_eq!(stats.decode_failures, 0);
        assert_eq!(stats.decoded, 8 * 4 * 4);
        assert!(stats.entries <= 8);
        assert!(stats.bytes <= 1024 * 1024);
        assert!(stats.evictions >= 1);
        // Actual retained bytes equal the sum of entry sizes (bounded).
        assert_eq!(stats.bytes, cache.bytes());
        assert!(cache.len() <= 8);
    }
}
