use super::*;
use crate::providers::dictation::store_fixture;

const THREAD: &str = "conversation";
const FIRST: &str = "b20c2ac1-65a1-4492-ae26-781335810ede";
const SECOND: &str = "another-message";

fn pcm_fixture() -> &'static [u8] {
    let mut wav = b"RIFF\xa4\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x80\x00\x00\x00".to_vec();
    for sample in [-32768_i16].into_iter().chain([16384; 63]) {
        wav.extend_from_slice(&sample.to_le_bytes());
    }
    wav.leak()
}

async fn record(uploads: &UploadStore, client_id: &str, input: Value) {
    let binding = Binding::from_params(
        &json!({"threadId": THREAD, "clientUserMessageId": client_id, "input": input}),
    );
    uploads.playback().record(uploads, binding).await;
}

#[tokio::test]
async fn dictation_playback_resolves_ordered_sparse_clips_after_relaunch() {
    let directory = tempfile::tempdir().unwrap();
    let uploads = UploadStore::open_in(directory.path().join("uploads")).unwrap();
    let (first, uploaded) = store_fixture(&uploads, pcm_fixture()).await;
    let draft = Playback::read(
        Some(&uploads),
        json!({"uploadId": first["uploadId"], "sha256": first["sha256"]}),
    )
    .await
    .unwrap();
    assert_eq!(draft["clips"][0]["durationMs"], 4);
    assert_eq!(draft["clips"][0]["levels"][0], 1.0);
    let (second, removed) = store_fixture(&uploads, b"remove this audio").await;
    let (third, _) = store_fixture(&uploads, b"unsupported waveform").await;
    record(
        &uploads,
        FIRST,
        json!([first, {"type":"text", "text":" then "},second,third]),
    )
    .await;
    record(
        &uploads,
        SECOND,
        json!([{"type":"text", "text":"  "}, first]),
    )
    .await;
    std::fs::remove_file(removed.path).unwrap();
    drop(uploads);
    let uploads = UploadStore::open_in(directory.path().join("uploads")).unwrap();
    let upper = FIRST.to_ascii_uppercase();
    let response = Playback::read(
        Some(&uploads),
        json!({"threadId":THREAD,"clientIds":[SECOND,"unknown",upper]}),
    )
    .await
    .unwrap();
    let clips = response["clips"].as_array().unwrap();
    assert_eq!(clips.len(), 3);
    assert_eq!(
        clips[0],
        json!({ "clientId": SECOND, "ordinal": 0, "uploadId": first["uploadId"], "sha256": first["sha256"], "path": uploaded.path, "bytes": uploaded.bytes, "durationMs": 4, "levels": ( [1.0_f32].into_iter().chain([0.5; 63]).collect::<Vec<_>>() ), "standalone": true })
    );
    assert_eq!(clips[1]["clientId"], upper);
    assert_eq!(clips[1]["ordinal"], 0);
    assert_eq!(clips[1]["standalone"], false);
    assert_eq!(clips[2]["ordinal"], 2);
    assert_eq!(clips[2]["uploadId"], third["uploadId"]);
    assert!(clips[2].get("levels").is_none());
    assert!(!response.to_string().contains("private alternate"));
    assert_eq!(
        Playback::read(
            Some(&uploads),
            json!({"threadId":"different","clientIds":[FIRST,SECOND]})
        )
        .await
        .unwrap(),
        json!({"clips":[]})
    );
    assert!(
        Playback::read(
            Some(&uploads),
            json!({"threadId":THREAD,"clientIds":[FIRST,upper]})
        )
        .await
        .is_err()
    );
}

#[tokio::test]
async fn dictation_playback_conflict_stays_unavailable_across_relaunch() {
    let directory = tempfile::tempdir().unwrap();
    let dir = directory.path().join("uploads");
    let uploads = UploadStore::open_in(dir.clone()).unwrap();
    let (first, _) = store_fixture(&uploads, b"first audio").await;
    let (second, _) = store_fixture(&uploads, b"second audio").await;
    let request = json!({"threadId":THREAD,"clientIds":[FIRST]});
    record(&uploads, FIRST, json!([first])).await;
    record(&uploads, &FIRST.to_ascii_uppercase(), json!([first])).await;
    assert_eq!(
        Playback::read(Some(&uploads), request.clone())
            .await
            .unwrap()["clips"][0]["uploadId"],
        first["uploadId"]
    );
    record(&uploads, &FIRST.to_ascii_uppercase(), json!([second])).await;
    drop(uploads);
    let uploads = UploadStore::open_in(dir).unwrap();
    record(&uploads, FIRST, json!([first])).await;
    assert_eq!(
        Playback::read(Some(&uploads), request).await.unwrap(),
        json!({"clips":[]})
    );
}

#[test]
fn dictation_playback_evicts_oldest_sends_within_count_and_encoded_bytes() {
    let mut sends: VecDeque<_> = (0..5)
        .map(|id| SendManifest {
            thread_id: "\"thread\\".to_owned(),
            client_key: id.to_string(),
            fingerprint: Some("sha".to_owned()),
            standalone: true,
            clips: Vec::new(),
        })
        .collect();
    let limit = serde_json::to_vec(&sends[0]).unwrap().len() * 2 + 3;
    let bytes = trim(&mut sends, 4, limit).unwrap();
    assert!(bytes.len() <= limit);
    assert_eq!(bytes, serde_json::to_vec(&sends).unwrap());
    assert_eq!(
        sends
            .iter()
            .map(|send| send.client_key.as_str())
            .collect::<Vec<_>>(),
        ["3", "4"]
    );
    trim(&mut sends, 1, limit).unwrap();
    assert_eq!(sends[0].client_key, "4");
}
