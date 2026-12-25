use super::{HttpState, auth::Authorized};
use crate::{
    config::HostPaths,
    storage::visual_store::{Resource, resolve},
};
use axum::{
    body::Body,
    extract::{Path, State},
    http::{HeaderMap, StatusCode, header},
    response::{IntoResponse, Response},
};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt},
    sync::Semaphore,
};

static READS: Semaphore = Semaphore::const_new(64);

pub(super) async fn manifest(
    State(state): State<HttpState>,
    _: Authorized,
    Path(id): Path<String>,
) -> Response {
    serve(state, id, None, HeaderMap::new()).await
}

pub(super) async fn file(
    State(state): State<HttpState>,
    _: Authorized,
    Path((id, path)): Path<(String, String)>,
    headers: HeaderMap,
) -> Response {
    serve(state, id, Some(path), headers).await
}

fn interval(value: &str, size: u64) -> Option<(u64, u64)> {
    let (a, b) = value.strip_prefix("bytes=")?.split_once('-')?;
    let (start, end) = if a.is_empty() {
        (size.saturating_sub(b.parse().ok()?), size)
    } else {
        (
            a.parse().ok()?,
            if b.is_empty() {
                size
            } else {
                b.parse::<u64>().ok()?.saturating_add(1).min(size)
            },
        )
    };
    (start < end).then_some((start, end))
}

async fn serve(state: HttpState, id: String, key: Option<String>, headers: HeaderMap) -> Response {
    let drain = state.requests.drain;
    let permit = tokio::select! {
        _=drain.cancelled()=>return StatusCode::SERVICE_UNAVAILABLE.into_response(),
        result=READS.acquire()=>result.expect("read admission stays open")
    };
    let resource =
        tokio::task::spawn_blocking(move || resolve(&HostPaths::from_env()?, &id, key.as_deref()))
            .await;
    let (file, len, mime) = match resource {
        Ok(Ok(Some(Resource::Manifest(bytes, _)))) => {
            return (
                [
                    (header::CONTENT_TYPE, "application/json"),
                    (header::CACHE_CONTROL, "private, no-store"),
                ],
                bytes,
            )
                .into_response();
        }
        Ok(Ok(Some(Resource::File(file, len, mime)))) => (file, len, mime),
        Ok(Ok(None)) => return StatusCode::NOT_FOUND.into_response(),
        _ => return StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    };
    let mut response = Response::builder()
        .header(header::CONTENT_TYPE, mime)
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CACHE_CONTROL, "private, no-store")
        .header("X-Content-Type-Options", "nosniff");
    let (start, end) = if let Some(value) = headers.get(header::RANGE) {
        let Some((start, end)) = value.to_str().ok().and_then(|v| interval(v, len)) else {
            return (
                StatusCode::RANGE_NOT_SATISFIABLE,
                [(header::CONTENT_RANGE, format!("bytes */{len}"))],
            )
                .into_response();
        };
        response = response.status(StatusCode::PARTIAL_CONTENT).header(
            header::CONTENT_RANGE,
            format!("bytes {start}-{}/{len}", end - 1),
        );
        (start, end)
    } else {
        (0, len)
    };
    let mut file = tokio::fs::File::from_std(file);
    if file.seek(std::io::SeekFrom::Start(start)).await.is_err() {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    }
    let stream = futures_util::stream::try_unfold(
        (file.take(end - start), permit, drain),
        |(mut reader, permit, drain)| async move {
            let mut buf = vec![0; 65536];
            let n = tokio::select! {
                _=drain.cancelled()=>return Err(std::io::Error::other("draining")),
                n=reader.read(&mut buf)=>n?,
            };
            buf.truncate(n);
            Ok((n != 0).then_some((buf, (reader, permit, drain))))
        },
    );
    response
        .header(header::CONTENT_LENGTH, end - start)
        .body(Body::from_stream(stream))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ranges_clamp_and_reject_empty_or_multiple_intervals() {
        assert_eq!(interval("bytes=7-", 10), Some((7, 10)));
        assert_eq!(interval("bytes=-3", 10), Some((7, 10)));
        assert_eq!(interval("bytes=0-1", 10), Some((0, 2)));
        assert_eq!(interval("bytes=7-12", 10), Some((7, 10)));
        for s in ["bytes=8-5", "bytes=10-", "bytes=1-2,4-5", "bytes=-0"] {
            assert_eq!(interval(s, 10), None)
        }
    }
}
