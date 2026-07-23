//! Platform transport surface used by the audio ability protocol engine.
//!
//! Implementations bind to fabric-sdk (`MessagePort`, `StreamPort`,
//! `DatagramPort`) or to a test harness. This crate never talks to the Hub
//! directly and never takes media fds.

use crate::protocol::{AudioControlMessage, AudioFeedbackDatagram};
use std::io::{self, Read, Write};

/// Reliable control channel (fabric `control` port, reliable_messages).
pub trait ControlTransport {
    type Error;

    fn send_control(
        &self,
        participant_id: Option<&str>,
        message: &AudioControlMessage,
    ) -> Result<(), Self::Error>;

    fn recv_control(&self) -> Result<(String, AudioControlMessage), Self::Error>;
}

/// Source → renderer compressed media (fabric `media` reliable_stream).
///
/// Writers emit a [`crate::delivery::MediaStreamHeader`] followed by container
/// bytes. Readers strip the header and hand the remainder to stream decode.
pub trait MediaStreamTransport {
    type Error;
    type Writer: Write + Send;
    type Reader: Read + Send;

    /// Open outbound media toward one logical destination set.
    ///
    /// Under `PerPeerUnicast` the source opens one writer per renderer.
    /// Under `RelayTree` / `Multicast` the source opens a single writer and the
    /// hub/router fans out according to the session plan.
    fn open_media_writer(&self, route_key: &str) -> Result<Self::Writer, Self::Error>;

    fn open_media_reader(&self) -> Result<Self::Reader, Self::Error>;
}

/// Renderer → coordinator latest-state feedback (fabric `feedback` datagram).
pub trait FeedbackTransport {
    type Error;

    fn send_feedback(&self, feedback: &AudioFeedbackDatagram) -> Result<(), Self::Error>;

    fn try_recv_feedback(&self) -> Result<Option<(String, AudioFeedbackDatagram)>, Self::Error>;
}

/// Convenience: write header + body to a media stream.
pub fn write_media_object<W: Write>(
    writer: &mut W,
    generation: u64,
    byte_length: u64,
    body: &mut dyn Read,
) -> io::Result<u64> {
    use crate::delivery::MediaStreamHeader;
    let header = MediaStreamHeader {
        generation,
        flags: MediaStreamHeader::FLAG_COMPRESSED_CONTAINER,
        byte_length,
    };
    writer.write_all(&header.to_bytes())?;
    let copied = io::copy(body, writer)?;
    writer.flush()?;
    Ok(copied)
}

/// Read header then return a reader limited to the object body when length is known.
pub struct MediaStreamBody<R: Read> {
    pub generation: u64,
    pub byte_length: u64,
    inner: R,
    remaining: Option<u64>,
}

impl<R: Read> MediaStreamBody<R> {
    pub fn open(mut reader: R) -> io::Result<Self> {
        use crate::delivery::MediaStreamHeader;
        let mut header_buf = [0u8; 20];
        reader.read_exact(&mut header_buf)?;
        let header = MediaStreamHeader::from_bytes(&header_buf)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "media header"))?;
        let remaining = (header.byte_length > 0).then_some(header.byte_length);
        Ok(Self {
            generation: header.generation,
            byte_length: header.byte_length,
            inner: reader,
            remaining,
        })
    }
}

impl<R: Read> Read for MediaStreamBody<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if let Some(left) = self.remaining {
            if left == 0 {
                return Ok(0);
            }
            let max = usize::try_from(left).unwrap_or(buf.len()).min(buf.len());
            let n = self.inner.read(&mut buf[..max])?;
            self.remaining = Some(left.saturating_sub(n as u64));
            Ok(n)
        } else {
            self.inner.read(buf)
        }
    }
}
