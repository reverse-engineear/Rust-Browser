use std::collections::VecDeque;
use std::fmt;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

pub const MAX_FRAME_DIMENSION: u32 = 16384;
pub const DEFAULT_MAX_FRAME_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FrameError {
    ZeroDimension,
    DimensionTooLarge { width: u32, height: u32 },
    InvalidStride { stride: usize, minimum: usize },
    SizeMismatch { expected: usize, actual: usize },
    InvalidTimestamp,
    FrameTooLarge { bytes: usize, limit: usize },
    BufferClosed,
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameError::ZeroDimension => f.write_str("frame dimensions must be non-zero"),
            FrameError::DimensionTooLarge { width, height } => write!(
                f,
                "frame dimensions {width}x{height} exceed maximum {MAX_FRAME_DIMENSION}"
            ),
            FrameError::InvalidStride { stride, minimum } => {
                write!(f, "frame stride {stride} is smaller than {minimum}")
            }
            FrameError::SizeMismatch { expected, actual } => {
                write!(f, "frame buffer needs {expected} bytes, got {actual}")
            }
            FrameError::InvalidTimestamp => f.write_str("frame timestamp must be finite"),
            FrameError::FrameTooLarge { bytes, limit } => {
                write!(f, "frame of {bytes} bytes exceeds limit of {limit} bytes")
            }
            FrameError::BufferClosed => f.write_str("frame buffer is closed"),
        }
    }
}

impl std::error::Error for FrameError {}

#[derive(Clone, Debug, PartialEq)]
pub struct FrameInfo {
    pub width: u32,
    pub height: u32,
    pub stride: usize,
    pub pts_ms: f64,
    pub duration_ms: f64,
    pub serial: u64,
}

impl FrameInfo {
    pub fn byte_len(&self) -> usize {
        self.stride.saturating_mul(self.height as usize)
    }
}

fn validate_layout(
    width: u32,
    height: u32,
    stride: usize,
    data_len: usize,
) -> Result<usize, FrameError> {
    if width == 0 || height == 0 {
        return Err(FrameError::ZeroDimension);
    }
    if width > MAX_FRAME_DIMENSION || height > MAX_FRAME_DIMENSION {
        return Err(FrameError::DimensionTooLarge { width, height });
    }
    let minimum = (width as usize)
        .checked_mul(4)
        .ok_or(FrameError::DimensionTooLarge { width, height })?;
    if stride < minimum {
        return Err(FrameError::InvalidStride {
            stride,
            minimum,
        });
    }
    let expected = stride
        .checked_mul(height as usize)
        .ok_or(FrameError::DimensionTooLarge { width, height })?;
    if expected != data_len {
        return Err(FrameError::SizeMismatch {
            expected,
            actual: data_len,
        });
    }
    Ok(expected)
}

#[derive(Clone, Debug)]
pub struct Frame {
    info: FrameInfo,
    data: Arc<Vec<u8>>,
    generation: u64,
}

impl Frame {
    pub fn from_packed_rgba(
        width: u32,
        height: u32,
        pts_ms: f64,
        serial: u64,
        data: Vec<u8>,
    ) -> Result<Self, FrameError> {
        let stride = (width as usize)
            .checked_mul(4)
            .ok_or(FrameError::DimensionTooLarge { width, height })?;
        Self::from_strided_rgba(width, height, stride, pts_ms, 0.0, serial, data)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn from_strided_rgba(
        width: u32,
        height: u32,
        stride: usize,
        pts_ms: f64,
        duration_ms: f64,
        serial: u64,
        data: Vec<u8>,
    ) -> Result<Self, FrameError> {
        if !pts_ms.is_finite() || !duration_ms.is_finite() {
            return Err(FrameError::InvalidTimestamp);
        }
        validate_layout(width, height, stride, data.len())?;
        Ok(Frame {
            info: FrameInfo {
                width,
                height,
                stride,
                pts_ms,
                duration_ms,
                serial,
            },
            data: Arc::new(data),
            generation: 0,
        })
    }

    pub(crate) fn with_generation(mut self, generation: u64) -> Self {
        self.generation = generation;
        self
    }

    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }

    pub fn info(&self) -> &FrameInfo {
        &self.info
    }

    pub fn width(&self) -> u32 {
        self.info.width
    }

    pub fn height(&self) -> u32 {
        self.info.height
    }

    pub fn stride(&self) -> usize {
        self.info.stride
    }

    pub fn pts_ms(&self) -> f64 {
        self.info.pts_ms
    }

    pub fn serial(&self) -> u64 {
        self.info.serial
    }

    pub fn data(&self) -> &[u8] {
        self.data.as_slice()
    }

    pub fn shared_data(&self) -> Arc<Vec<u8>> {
        Arc::clone(&self.data)
    }

    pub fn byte_len(&self) -> usize {
        self.data.len()
    }

    pub fn copy_into(&self, destination: &mut [u8]) -> Result<(), FrameError> {
        let source = self.data.as_slice();
        if destination.len() < source.len() {
            return Err(FrameError::SizeMismatch {
                expected: source.len(),
                actual: destination.len(),
            });
        }
        destination[..source.len()].copy_from_slice(source);
        Ok(())
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FrameBufferStats {
    pub capacity: usize,
    pub len: usize,
    pub pushed: u64,
    pub evicted: u64,
    pub closed: bool,
    pub last_serial: u64,
}

struct BufferState {
    slots: VecDeque<Frame>,
    closed: bool,
    pushed: u64,
    evicted: u64,
    last_serial: u64,
}

struct FrameBufferInner {
    state: Mutex<BufferState>,
    cv: Condvar,
    capacity: usize,
    max_frame_bytes: usize,
}

#[derive(Clone)]
pub struct FrameBuffer {
    inner: Arc<FrameBufferInner>,
}

impl fmt::Debug for FrameBuffer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("FrameBuffer")
            .field("capacity", &self.inner.capacity)
            .field("max_frame_bytes", &self.inner.max_frame_bytes)
            .field("stats", &self.stats())
            .finish()
    }
}

fn lock_state(inner: &FrameBufferInner) -> MutexGuard<'_, BufferState> {
    inner.state.lock().unwrap_or_else(|e| e.into_inner())
}

impl FrameBuffer {
    pub fn new(capacity: usize, max_frame_bytes: usize) -> Self {
        let capacity = capacity.max(1);
        let max_frame_bytes = max_frame_bytes.max(4);
        FrameBuffer {
            inner: Arc::new(FrameBufferInner {
                state: Mutex::new(BufferState {
                    slots: VecDeque::with_capacity(capacity),
                    closed: false,
                    pushed: 0,
                    evicted: 0,
                    last_serial: 0,
                }),
                cv: Condvar::new(),
                capacity,
                max_frame_bytes,
            }),
        }
    }

    pub fn capacity(&self) -> usize {
        self.inner.capacity
    }

    pub fn max_frame_bytes(&self) -> usize {
        self.inner.max_frame_bytes
    }

    pub fn len(&self) -> usize {
        lock_state(&self.inner).slots.len()
    }

    pub fn is_empty(&self) -> bool {
        lock_state(&self.inner).slots.is_empty()
    }

    pub fn is_closed(&self) -> bool {
        lock_state(&self.inner).closed
    }

    pub fn stats(&self) -> FrameBufferStats {
        let state = lock_state(&self.inner);
        FrameBufferStats {
            capacity: self.inner.capacity,
            len: state.slots.len(),
            pushed: state.pushed,
            evicted: state.evicted,
            closed: state.closed,
            last_serial: state.last_serial,
        }
    }

    pub fn push(&self, frame: Frame) -> Result<u64, FrameError> {
        let bytes = frame.byte_len();
        if bytes > self.inner.max_frame_bytes {
            return Err(FrameError::FrameTooLarge {
                bytes,
                limit: self.inner.max_frame_bytes,
            });
        }
        let serial = frame.serial();
        let mut state = lock_state(&self.inner);
        if state.closed {
            return Err(FrameError::BufferClosed);
        }
        if state.slots.len() >= self.inner.capacity {
            state.slots.pop_front();
            state.evicted = state.evicted.saturating_add(1);
        }
        state.slots.push_back(frame);
        state.pushed = state.pushed.saturating_add(1);
        state.last_serial = state.last_serial.max(serial);
        drop(state);
        self.inner.cv.notify_all();
        Ok(serial)
    }

    pub fn latest(&self) -> Option<Frame> {
        lock_state(&self.inner).slots.back().cloned()
    }

    pub fn oldest(&self) -> Option<Frame> {
        lock_state(&self.inner).slots.front().cloned()
    }

    pub fn get(&self, index: usize) -> Option<Frame> {
        lock_state(&self.inner).slots.get(index).cloned()
    }

    pub fn pop(&self) -> Option<Frame> {
        lock_state(&self.inner).slots.pop_front()
    }

    pub fn snapshot(&self) -> Vec<Frame> {
        lock_state(&self.inner).slots.iter().cloned().collect()
    }

    pub fn clear(&self) {
        lock_state(&self.inner).slots.clear();
    }

    pub fn close(&self) {
        let mut state = lock_state(&self.inner);
        state.closed = true;
        drop(state);
        self.inner.cv.notify_all();
    }

    pub fn wait_for_frame(&self, after_serial: u64, timeout: Duration) -> Option<Frame> {
        let started = Instant::now();
        let mut state = lock_state(&self.inner);
        loop {
            if let Some(frame) = state
                .slots
                .iter()
                .rev()
                .find(|frame| frame.serial() > after_serial)
            {
                return Some(frame.clone());
            }
            if state.closed {
                return None;
            }
            let elapsed = started.elapsed();
            if elapsed >= timeout {
                return None;
            }
            let (guard, _) = self
                .inner
                .cv
                .wait_timeout(state, timeout - elapsed)
                .unwrap_or_else(|e| e.into_inner());
            state = guard;
        }
    }
}

pub trait FrameSink: Send + Sync {
    fn submit(&self, frame: Frame) -> Result<u64, FrameError>;
    fn close(&self);
}

impl FrameSink for FrameBuffer {
    fn submit(&self, frame: Frame) -> Result<u64, FrameError> {
        self.push(frame)
    }

    fn close(&self) {
        FrameBuffer::close(self);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(serial: u64, width: u32, height: u32) -> Frame {
        let data = vec![serial as u8; (width * height * 4) as usize];
        Frame::from_packed_rgba(width, height, serial as f64 * 10.0, serial, data).unwrap()
    }

    #[test]
    fn frame_validates_layout() {
        assert_eq!(
            Frame::from_packed_rgba(0, 4, 0.0, 1, vec![]).unwrap_err(),
            FrameError::ZeroDimension
        );
        assert!(matches!(
            Frame::from_packed_rgba(MAX_FRAME_DIMENSION + 1, 1, 0.0, 1, vec![]).unwrap_err(),
            FrameError::DimensionTooLarge { .. }
        ));
        assert!(matches!(
            Frame::from_strided_rgba(4, 4, 8, 0.0, 0.0, 1, vec![0; 32]).unwrap_err(),
            FrameError::InvalidStride { .. }
        ));
        assert!(matches!(
            Frame::from_packed_rgba(2, 2, 0.0, 1, vec![0; 15]).unwrap_err(),
            FrameError::SizeMismatch {
                expected: 16,
                actual: 15
            }
        ));
        assert_eq!(
            Frame::from_packed_rgba(2, 2, f64::NAN, 1, vec![0; 16]).unwrap_err(),
            FrameError::InvalidTimestamp
        );
    }

    #[test]
    fn strided_frame_round_trips() {
        let stride = 20;
        let mut data = vec![0u8; stride * 3];
        for y in 0..3 {
            for x in 0..4 {
                for c in 0..4 {
                    data[y * stride + x * 4 + c] = (y * 16 + x * 4 + c) as u8;
                }
            }
        }
        let frame = Frame::from_strided_rgba(4, 3, stride, 12.5, 33.0, 9, data.clone()).unwrap();
        assert_eq!(frame.info().byte_len(), 60);
        assert_eq!(frame.stride(), stride);
        assert_eq!(frame.pts_ms(), 12.5);
        assert_eq!(frame.serial(), 9);
        let mut destination = vec![0u8; 64];
        frame.copy_into(&mut destination).unwrap();
        assert_eq!(&destination[..60], data.as_slice());
        assert_eq!(&destination[60..], &[0u8; 4]);
        let mut too_small = vec![0u8; 59];
        assert!(matches!(
            frame.copy_into(&mut too_small).unwrap_err(),
            FrameError::SizeMismatch { .. }
        ));
    }

    #[test]
    fn ring_is_bounded_and_evicts_oldest() {
        let buffer = FrameBuffer::new(3, 1024);
        for serial in 1..=5 {
            buffer.push(frame(serial, 2, 2)).unwrap();
        }
        let stats = buffer.stats();
        assert_eq!(stats.len, 3);
        assert_eq!(stats.capacity, 3);
        assert_eq!(stats.pushed, 5);
        assert_eq!(stats.evicted, 2);
        assert_eq!(stats.last_serial, 5);
        let serials: Vec<u64> = buffer.snapshot().iter().map(Frame::serial).collect();
        assert_eq!(serials, vec![3, 4, 5]);
        assert_eq!(buffer.latest().unwrap().serial(), 5);
        assert_eq!(buffer.oldest().unwrap().serial(), 3);
        assert_eq!(buffer.pop().unwrap().serial(), 3);
        assert_eq!(buffer.pop().unwrap().serial(), 4);
        assert_eq!(buffer.pop().unwrap().serial(), 5);
        assert!(buffer.pop().is_none());
        assert!(buffer.is_empty());
    }

    #[test]
    fn ring_rejects_oversized_frames_and_closed_buffer() {
        let buffer = FrameBuffer::new(2, 16);
        let oversized = frame(1, 4, 4);
        assert_eq!(
            buffer.push(oversized).unwrap_err(),
            FrameError::FrameTooLarge {
                bytes: 64,
                limit: 16
            }
        );
        assert_eq!(buffer.len(), 0);
        buffer.push(frame(1, 2, 2)).unwrap();
        buffer.close();
        assert_eq!(
            buffer.push(frame(2, 2, 2)).unwrap_err(),
            FrameError::BufferClosed
        );
        assert!(buffer.wait_for_frame(0, Duration::ZERO).is_some());
        assert!(buffer.wait_for_frame(1, Duration::ZERO).is_none());
    }

    #[test]
    fn ring_accepts_new_frame_after_close_lookup() {
        let buffer = FrameBuffer::new(2, 1024);
        buffer.push(frame(1, 2, 2)).unwrap();
        buffer.push(frame(2, 2, 2)).unwrap();
        let found = buffer.wait_for_frame(1, Duration::from_millis(10)).unwrap();
        assert_eq!(found.serial(), 2);
        assert!(buffer.wait_for_frame(2, Duration::from_millis(10)).is_none());
    }

    #[test]
    fn wait_for_frame_wakes_on_push_and_close() {
        let buffer = FrameBuffer::new(4, 1024);
        let producer = buffer.clone();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            producer.push(frame(7, 2, 2)).unwrap();
        });
        let found = buffer.wait_for_frame(0, Duration::from_secs(2)).unwrap();
        assert_eq!(found.serial(), 7);
        handle.join().unwrap();

        let closer = buffer.clone();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            closer.close();
        });
        let started = Instant::now();
        assert!(buffer.wait_for_frame(7, Duration::from_secs(2)).is_none());
        assert!(started.elapsed() < Duration::from_secs(1));
        handle.join().unwrap();
    }

    #[test]
    fn sink_trait_submits_and_closes() {
        let buffer = FrameBuffer::new(2, 1024);
        let sink: &dyn FrameSink = &buffer;
        assert_eq!(sink.submit(frame(3, 2, 2)).unwrap(), 3);
        sink.close();
        assert!(buffer.is_closed());
        assert_eq!(buffer.latest().unwrap().serial(), 3);
    }
}
