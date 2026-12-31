//! Read and commit versions (minigraf#1031). The Python, Java, Android and
//! Swift bindings and the template share this file.
use super::*;
use std::time::Duration;

const NUMBERS: &str = "(query [:find ?n :where [?e :n ?n]])";
const STUCK: Duration = Duration::from_secs(20);

fn put(db: &MiniGrafDb, n: i64) {
    db.execute(format!("(transact [[:e{n} :n {n}]])"))
        .expect("transact");
}

fn cursor(db: &MiniGrafDb) -> Arc<MiniGrafCursor> {
    db.query(NUMBERS.into()).expect("query")
}

fn drain(cursor: &MiniGrafCursor) -> usize {
    std::iter::from_fn(|| cursor.next_batch(1).expect("batch")).count()
}

fn error<T>(result: Result<T, MiniGrafError>, text: &str) {
    let e = result.err().expect("expected an error").to_string();
    assert!(e.contains(text), "expected {text}: {e}");
}

fn reading(cursor: &MiniGrafCursor) -> bool {
    matches!(
        *cursor.inner.lock().expect("lock"),
        Some(CursorState::Reading(_))
    )
}

fn temp_dir(name: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "minigraf_ffi_version_{name}_{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("dir");
    dir
}

#[test]
fn a_cursor_keeps_its_version_past_the_end() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let empty = cursor(&db);
    assert_eq!(empty.snapshot_version().expect("empty"), 0);
    assert_eq!(drain(&empty), 0);
    assert_eq!(empty.snapshot_version().expect("empty, ended"), 0);

    put(&db, 1);
    put(&db, 2);
    let prepared = db.prepare(NUMBERS.into()).expect("prepare");
    let hides_the_second = "(query [:find ?n :as-of 1 :where [?e :n ?n]])";
    let cursors = [
        (cursor(&db), 2),
        (prepared.query(HashMap::new()).expect("prepared"), 2),
        (db.query(hides_the_second.into()).expect("filtered"), 1),
    ];
    let unasked = cursor(&db);
    put(&db, 3);
    for (c, rows) in cursors {
        assert_eq!(c.snapshot_version().expect("before a batch"), 2);
        assert!(c.next_batch(1).expect("batch").is_some());
        assert_eq!(c.snapshot_version().expect("between batches"), 2);
        assert!(reading(&c));
        assert_eq!(drain(&c), rows - 1);
        assert!(!reading(&c), "the end releases the core cursor");
        assert_eq!(c.snapshot_version().expect("after the end"), 2);
        assert!(c.next_batch(1).expect("still ended").is_none());
    }
    assert_eq!(drain(&unasked), 2);
    assert_eq!(unasked.snapshot_version().expect("first asked"), 2);
}

#[test]
fn a_closed_cursor_has_no_version() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    put(&db, 1);
    let open = cursor(&db);
    let ended = cursor(&db);
    drain(&ended);
    assert_eq!(ended.snapshot_version().expect("ended"), 1);
    for c in [open, ended] {
        c.close();
        error(c.snapshot_version(), "[API-018]");
        assert!(c.next_batch(1).expect("closed").is_none());
    }
}

/// Core's page reads fail once the file is cut short.
#[cfg(unix)]
#[test]
fn a_failed_lookup_is_retried_while_reading_and_kept_after_the_end() {
    let dir = temp_dir("failed");
    let path = dir.join("g.graph");
    {
        let db = minigraf::Minigraf::open(&path).expect("create");
        db.execute("(transact [[:e1 :n 1]])").expect("transact");
        db.checkpoint().expect("checkpoint");
    }
    let whole = std::fs::read(&path).expect("read");
    let options = OpenOptions {
        page_cache_size: Some(0),
        read_only: Some(true),
        ..Default::default()
    };
    let db =
        MiniGrafDb::open_with_options(path.to_str().expect("utf8").into(), options).expect("open");
    let reads = cursor(&db);
    let ends = cursor(&db);
    assert!(ends.next_batch(1).expect("batch").is_some());
    let file = std::fs::OpenOptions::new()
        .write(true)
        .open(&path)
        .expect("open the file");
    file.set_len(0).expect("cut");

    let first = reads.snapshot_version().expect_err("no pages").to_string();
    assert!(
        ends.next_batch(1)
            .expect("the end is not an error")
            .is_none()
    );
    assert!(!reading(&ends), "a failed lookup releases the core cursor");

    std::io::Write::write_all(&mut &file, &whole).expect("restore");
    assert_eq!(reads.snapshot_version().expect("retried"), 1);
    assert_eq!(drain(&reads), 1);
    for _ in 0..2 {
        assert!(ends.next_batch(1).expect("still ended").is_none());
        error(ends.snapshot_version(), &first);
    }
    ends.close();
    error(ends.snapshot_version(), "[API-018]");
    drop(db);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_commit_gives_its_own_number() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    put(&db, 1);
    let before = cursor(&db);

    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:a :n 2]])".into()).expect("one");
    tx.execute("(retract [[:e1 :n 1]])".into()).expect("two");
    let v = tx.commit_with_version().expect("commit").expect("facts");
    assert_eq!(v, 2);
    assert!(!tx.is_open());
    error(tx.commit_with_version(), "[API-018]");
    assert!(before.snapshot_version().expect("before") < v);
    assert_eq!(cursor(&db).snapshot_version().expect("after"), v);

    let queried = db.begin_write().expect("begin");
    queried.execute(NUMBERS.into()).expect("query");
    let empty = db.begin_write_with(TxOptions::default());
    error(empty, "[INT-001]");
    assert_eq!(queried.commit_with_version().expect("commit"), None);

    let absent = db.begin_write().expect("begin");
    absent
        .execute("(retract [[:z :n 9]])".into())
        .expect("retract");
    assert_eq!(absent.commit_with_version().expect("commit"), Some(3));

    let rolled_back = db.begin_write().expect("begin");
    rolled_back.rollback().expect("rollback");
    error(rolled_back.commit_with_version(), "[API-018]");

    let plain = db.begin_write().expect("begin");
    plain
        .execute("(transact [[:b :n 4]])".into())
        .expect("stage");
    plain.commit().expect("commit");
    assert_eq!(cursor(&db).snapshot_version().expect("plain commit"), 4);
}

#[test]
fn numbers_past_the_signed_range_are_exact() {
    let dir = temp_dir("unsigned");
    let path = dir.join("g.graph");
    let last = u64::MAX - 1;
    let mut writer =
        minigraf::LogWriter::create(&path, minigraf::OpenOptions::new()).expect("create");
    writer
        .append(&minigraf::FactRecord {
            entity: minigraf::EntityId::nil(),
            attribute: ":n".into(),
            value: Value::Integer(1),
            tx_count: last,
            tx_id: 1,
            valid_from: 0,
            valid_to: i64::MAX,
            asserted: true,
        })
        .expect("append");
    writer.finish().expect("finish");
    let db = MiniGrafDb::open(path.to_str().expect("utf8").into()).expect("open");
    let c = cursor(&db);
    assert_eq!(c.snapshot_version().expect("reading"), last);
    drain(&c);
    assert_eq!(c.snapshot_version().expect("ended"), last);
    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:a :n 2]])".into()).expect("stage");
    assert_eq!(tx.commit_with_version().expect("commit"), Some(u64::MAX));
    drop((c, tx, db));
    let _ = std::fs::remove_dir_all(&dir);
}

/// Calls back into the cursor or transaction that runs it.
#[derive(Default)]
struct CallsBack {
    cursor: Mutex<Option<Arc<MiniGrafCursor>>>,
    tx: Mutex<Option<Arc<MiniGrafWriteTransaction>>>,
    /// Calls made while a cursor or transaction was set.
    refused: std::sync::atomic::AtomicUsize,
}

impl MiniGrafPredicate for CallsBack {
    fn test(&self, _value: MiniGrafValue) -> Result<bool, MiniGrafUdfError> {
        if let Some(cursor) = self.cursor.lock().expect("cursor").as_ref() {
            error(cursor.next_batch(1), "already reading a batch");
            error(cursor.snapshot_version(), "already reading a batch");
            self.refused
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        if let Some(tx) = self.tx.lock().expect("tx").as_ref() {
            error(tx.commit_with_version(), "[INT-001]");
            self.refused
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
        Ok(true)
    }
}

#[test]
fn a_user_function_cannot_call_what_runs_it() {
    let (send, done) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let db = MiniGrafDb::open_in_memory().expect("open");
        put(&db, 1);
        let udf = Arc::new(CallsBack::default());
        db.register_predicate("callback?".into(), udf.clone())
            .expect("register");
        let q = "(query [:find ?n :where [?e :n ?n] [(callback? ?n)]])";

        let c = db.query(q.into()).expect("query");
        *udf.cursor.lock().expect("cursor") = Some(c.clone());
        assert!(c.next_batch(10).expect("the query goes on").is_some());
        assert_eq!(c.snapshot_version().expect("usable afterwards"), 1);
        assert_eq!(drain(&c), 0);
        *udf.cursor.lock().expect("cursor") = None;
        let refused = udf.refused.load(std::sync::atomic::Ordering::SeqCst);
        assert_eq!(refused, 1);

        let tx = db.begin_write().expect("begin");
        tx.execute("(transact [[:b :n 2]])".into()).expect("stage");
        *udf.tx.lock().expect("tx") = Some(tx.clone());
        tx.execute(q.into()).expect("the statement goes on");
        *udf.tx.lock().expect("tx") = None;
        assert_eq!(tx.commit_with_version().expect("still open"), Some(2));
        assert_eq!(udf.refused.load(std::sync::atomic::Ordering::SeqCst), 3);
        let _ = send.send(());
    });
    done.recv_timeout(STUCK).expect("no deadlock or failure");
}

/// Holds a batch open until told to go on.
struct Waits {
    started: Mutex<std::sync::mpsc::Sender<()>>,
    go_on: Mutex<std::sync::mpsc::Receiver<()>>,
}

impl MiniGrafPredicate for Waits {
    fn test(&self, _value: MiniGrafValue) -> Result<bool, MiniGrafUdfError> {
        self.started
            .lock()
            .expect("started")
            .send(())
            .expect("send");
        self.go_on
            .lock()
            .expect("go on")
            .recv_timeout(STUCK)
            .expect("receive");
        Ok(true)
    }
}

#[test]
fn another_thread_waits_for_the_batch() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    put(&db, 1);
    let (started, has_started) = std::sync::mpsc::channel();
    let (go_on, may_go_on) = std::sync::mpsc::channel();
    db.register_predicate(
        "waits?".into(),
        Arc::new(Waits {
            started: Mutex::new(started),
            go_on: Mutex::new(may_go_on),
        }),
    )
    .expect("register");
    let c = db
        .query("(query [:find ?n :where [?e :n ?n] [(waits? ?n)]])".into())
        .expect("query");
    let reads = c.clone();
    let reader = std::thread::spawn(move || drain(&reads));
    has_started.recv_timeout(STUCK).expect("a batch is running");
    let (send, version) = std::sync::mpsc::channel();
    let asks = c.clone();
    let (asking, is_asking) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        asking.send(()).expect("asking");
        send.send(asks.snapshot_version())
    });
    is_asking
        .recv_timeout(STUCK)
        .expect("the other thread runs");
    assert!(
        version.recv_timeout(Duration::from_millis(200)).is_err(),
        "waits for the batch"
    );
    go_on.send(()).expect("go on");
    let version = version.recv_timeout(STUCK).expect("not stuck");
    assert_eq!(version.expect("version"), 1);
    assert_eq!(reader.join().expect("join"), 1);
}
