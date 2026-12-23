// SPDX-License-Identifier: Apache-2.0

//! An upstream stream that can open its connection on the first write.
//!
//! Request middleware can answer a request itself. A relay given a deferred
//! upstream dials the original server only when it first forwards bytes to
//! it, so a request that middleware answers never reaches the server.

use std::future::Future;
use std::io;
use std::pin::Pin;
use std::task::{Context, Poll, Waker, ready};

use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

pub trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}

type Connect = Pin<Box<dyn Future<Output = io::Result<Box<dyn Stream>>> + Send>>;

pub struct Upstream {
    state: State,
    /// A read waiting for the connection.
    reader: Option<Waker>,
}

enum State {
    /// Nothing was written yet.
    Deferred(Connect),
    Connecting(Connect),
    Connected(Box<dyn Stream>),
    Failed,
}

impl Upstream {
    /// An upstream that is already connected.
    pub fn connected(stream: impl Stream + 'static) -> Self {
        Self {
            state: State::Connected(Box::new(stream)),
            reader: None,
        }
    }

    /// An upstream that runs `connect` when the relay first writes to it.
    pub fn deferred<S: Stream + 'static>(
        connect: impl Future<Output = io::Result<S>> + Send + 'static,
    ) -> Self {
        Self {
            state: State::Deferred(Box::pin(async move {
                let stream: Box<dyn Stream> = Box::new(connect.await?);
                Ok(stream)
            })),
            reader: None,
        }
    }

    /// Connect if needed. Only writes connect; reads wait.
    fn poll_connect(&mut self, cx: &mut Context<'_>) -> Poll<io::Result<Pin<&mut dyn Stream>>> {
        let mut connect = match std::mem::replace(&mut self.state, State::Failed) {
            State::Deferred(connect) | State::Connecting(connect) => connect,
            settled => {
                self.state = settled;
                return self.stream();
            }
        };
        match connect.as_mut().poll(cx) {
            Poll::Pending => {
                self.state = State::Connecting(connect);
                return Poll::Pending;
            }
            Poll::Ready(result) => {
                if let Some(reader) = self.reader.take() {
                    reader.wake();
                }
                // A failed connection leaves the state failed.
                self.state = State::Connected(result?);
            }
        }
        self.stream()
    }

    fn stream(&mut self) -> Poll<io::Result<Pin<&mut dyn Stream>>> {
        Poll::Ready(match &mut self.state {
            State::Connected(stream) => Ok(Pin::new(stream.as_mut())),
            _ => Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "upstream connection failed",
            )),
        })
    }

    fn is_unconnected(&self) -> bool {
        matches!(self.state, State::Deferred(_) | State::Connecting(_))
    }
}

impl AsyncRead for Upstream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if this.is_unconnected() {
            this.reader = Some(cx.waker().clone());
            return Poll::Pending;
        }
        ready!(this.stream())?.poll_read(cx, buf)
    }
}

impl AsyncWrite for Upstream {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        ready!(self.get_mut().poll_connect(cx))?.poll_write(cx, buf)
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if matches!(this.state, State::Deferred(_)) {
            return Poll::Ready(Ok(()));
        }
        ready!(this.poll_connect(cx))?.poll_flush(cx)
    }

    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        if matches!(this.state, State::Deferred(_)) {
            return Poll::Ready(Ok(()));
        }
        ready!(this.poll_connect(cx))?.poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt, duplex};

    fn counting(dials: &Arc<AtomicUsize>) -> (Upstream, tokio::io::DuplexStream) {
        let (near, far) = duplex(64);
        let dials = Arc::clone(dials);
        let upstream = Upstream::deferred(async move {
            dials.fetch_add(1, Ordering::SeqCst);
            Ok(near)
        });
        (upstream, far)
    }

    #[tokio::test]
    async fn connects_only_when_written_to() {
        let dials = Arc::new(AtomicUsize::new(0));
        let (mut upstream, mut server) = counting(&dials);
        upstream.flush().await.unwrap();
        upstream.shutdown().await.unwrap();
        let mut byte = [0_u8; 1];
        let read = tokio::time::timeout(
            std::time::Duration::from_millis(50),
            upstream.read(&mut byte),
        );
        assert!(read.await.is_err(), "a read waits instead of connecting");
        assert_eq!(dials.load(Ordering::SeqCst), 0);

        upstream.write_all(b"hello").await.unwrap();
        let mut received = [0_u8; 5];
        server.read_exact(&mut received).await.unwrap();
        assert_eq!(&received, b"hello");
        server.write_all(b"ok").await.unwrap();
        let mut reply = [0_u8; 2];
        upstream.read_exact(&mut reply).await.unwrap();
        assert_eq!(&reply, b"ok");
        assert_eq!(dials.load(Ordering::SeqCst), 1);
    }

    #[tokio::test]
    async fn a_waiting_read_wakes_when_a_write_connects() {
        let dials = Arc::new(AtomicUsize::new(0));
        let (upstream, mut server) = counting(&dials);
        let (mut reader, mut writer) = tokio::io::split(upstream);
        let read = tokio::spawn(async move {
            let mut reply = [0_u8; 2];
            reader.read_exact(&mut reply).await.map(|_| reply)
        });
        tokio::task::yield_now().await;
        writer.write_all(b"x").await.unwrap();
        server.write_all(b"ok").await.unwrap();
        assert_eq!(&read.await.unwrap().unwrap(), b"ok");
    }

    #[tokio::test]
    async fn a_failed_connection_fails_every_write() {
        let mut upstream = Upstream::deferred(async {
            Err::<tokio::io::DuplexStream, _>(io::Error::other("unreachable"))
        });
        assert_eq!(
            upstream.write(b"a").await.unwrap_err().to_string(),
            "unreachable"
        );
        assert_eq!(
            upstream.write(b"a").await.unwrap_err().kind(),
            io::ErrorKind::NotConnected
        );
    }
}
