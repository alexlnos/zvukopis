use std::path::PathBuf;
use zvuk_core::{Library, MeetingSource, SpeechModel, Stage, Storage};

fn fixture() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../fixtures/library-v1.json")
}

#[test]
fn extensions_and_file_urls_survive_a_real_edit() {
    let dir = tempfile::tempdir().unwrap();
    let store = Storage::new(dir.path());
    let mut data: serde_json::Value =
        serde_json::from_slice(&std::fs::read(fixture()).unwrap()).unwrap();
    data["vendor"] = serde_json::json!({"version":2});
    data["recordings"][0]["future"] = serde_json::json!(true);
    data["recordings"][0]["transcript"]["phrases"][0]["confidence"] = serde_json::json!(0.8);
    let source = dir.path().join("план #1 %.mp4");
    let url = url::Url::from_file_path(&source).unwrap().to_string();
    data["recordings"][0]["source"] = url.clone().into();
    std::fs::write(store.index(), serde_json::to_vec(&data).unwrap()).unwrap();
    let mut library = store.load().unwrap();
    assert_eq!(library.recordings[0].source, source);
    library.recordings[0].favorite = Some(true);
    store.save(&library).unwrap();
    let saved: serde_json::Value =
        serde_json::from_slice(&std::fs::read(store.index()).unwrap()).unwrap();
    assert_eq!(saved["vendor"], data["vendor"]);
    assert_eq!(saved["recordings"][0]["source"], url);
    assert_eq!(saved["recordings"][0]["future"], true);
    assert_eq!(
        saved["recordings"][0]["transcript"]["phrases"][0]["confidence"],
        0.8
    );
}

#[test]
fn reads_native_library_fixture_and_preserves_semantics() {
    let data = std::fs::read(fixture()).unwrap();
    let library: Library = serde_json::from_slice(&data).unwrap();
    assert_eq!(library.projects[0].name, "Демо");
    let record = &library.recordings[0];
    assert_eq!(record.created, 1_772_388_051.25);
    assert_eq!(record.file_created, Some(1_772_388_000.0));
    assert_eq!(record.model, SpeechModel::GigaAm4);
    assert_eq!(record.capture, Some(MeetingSource::Display));
    assert_eq!(record.status, Stage::Ready);
    assert_eq!(record.speaker_count, Some(2));
    assert_eq!(record.transcript.phrases[1].manual_speaker, Some(true));
    let encoded = serde_json::to_string(&library).unwrap();
    assert!(encoded.contains("fileCreated"));
    assert!(encoded.contains("manualSpeaker"));
    assert!(encoded.contains("wordStarts"));
    let again: Library = serde_json::from_str(&encoded).unwrap();
    assert_eq!(again, library);
}

#[test]
fn native_storage_round_trip_requeues_interrupted_work() {
    let dir = tempfile::tempdir().unwrap();
    let store = Storage::new(dir.path());
    let mut library: Library = serde_json::from_slice(&std::fs::read(fixture()).unwrap()).unwrap();
    library.recordings[0].status = Stage::Transcribing;
    store.save(&library).unwrap();
    let loaded = store.load().unwrap();
    assert_eq!(loaded.recordings[0].status, Stage::Queued);
    assert_eq!(store.copy(&loaded.recordings[0]), None); // no managed media in fixture
}
