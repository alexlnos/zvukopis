use zvuk_core::{Phrase, Transcript};

#[test]
fn editing_both_edges_is_atomic_and_invalidates_only_out_of_range_words() {
    let mut text = Transcript::default();
    let mut middle = Phrase::new(1., 3., 1, "two words");
    middle.word_starts = Some(vec![1.2, 2.4]);
    middle.manual_speaker = Some(true);
    text.phrases = vec![
        Phrase::new(0., 1., 0, "one"),
        middle,
        Phrase::new(3., 4., 0, "last"),
    ];
    let before = text.clone();
    for (start, end) in [
        (0.99, 2.9),
        (1.1, 3.1),
        (1., 1.08),
        (2., 1.),
        (f64::NAN, 3.),
        (1., f64::INFINITY),
    ] {
        assert!(text.retime(1, start, end, 4.).is_err());
        assert_eq!(text, before);
    }
    assert!(text.retime(1, 1., 2., 1.9).is_err());
    assert!(text.retime(3, 1., 2., 4.).is_err());
    assert_eq!(text, before);
    text.retime(1, 1.1, 2.9, 4.).unwrap();
    assert_eq!(text.phrases[1].word_starts, Some(vec![1.2, 2.4]));
    text.retime(1, 1.1, 2.4, 4.).unwrap();
    assert_eq!(text.phrases[1].word_starts, None);
    assert_eq!(text.phrases[1].id, before.phrases[1].id);
    assert_eq!(text.phrases[1].manual_speaker, Some(true));
    assert_eq!(text.phrases[0], before.phrases[0]);
    assert_eq!(text.phrases[2], before.phrases[2]);
}

#[test]
fn split_and_merge_keep_manual_speaker_id_and_valid_word_positions() {
    let mut text = Transcript::default();
    let mut line = Phrase::new(0., 4., 0, "Пример двух реплик");
    line.word_starts = Some(vec![0.1, 1.7, 3.0]);
    line.manual_speaker = Some(true);
    text.phrases.push(line.clone());
    assert!(text.split(0.05).is_err());
    assert!(text.split(4.).is_err());
    text.split(1.7).unwrap();
    assert_eq!(text.phrases[0].id, line.id);
    assert_ne!(text.phrases[1].id, line.id);
    assert_eq!(text.phrases[1].word_starts, Some(vec![1.7, 3.]));
    assert_eq!(text.phrases[1].manual_speaker, Some(true));
    assert!(text.merge(0..2));
    assert_eq!(text.phrases, vec![line]);
}

#[cfg(feature = "diarization-cpu")]
#[test]
fn locked_capture_is_not_imported_and_uncommitted_data_survives() {
    use zvuk_core::{MeetingSource, SpeechModel, Storage, capture};
    let root = tempfile::tempdir().unwrap();
    let store = Storage::new(root.path());
    let session = capture::Session {
        id: uuid::Uuid::new_v4(),
        project: None,
        source: MeetingSource::Audio,
        title: "fixture".into(),
        transcribe: false,
        diarize: false,
        model: SpeechModel::GigaAm4,
        language: "ru".into(),
        created: 0.,
    };
    let dir = capture::begin(&store, &session).unwrap();
    let writer = std::fs::File::create(dir.join("writer.lock")).unwrap();
    writer.lock().unwrap();
    std::fs::write(dir.join("capture.pcm"), [0; 128]).unwrap();
    assert!(capture::finish(&store, session.id).is_err());
    assert!(capture::acknowledge(&store, session.id).is_err());
    assert_eq!(capture::pending(&store).unwrap(), vec![session.id]);
    assert_eq!(
        std::fs::metadata(dir.join("capture.pcm")).unwrap().len(),
        128
    );
}
