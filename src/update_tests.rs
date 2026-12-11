use super::*;

const UPDATE: &str = "(update [:where [?e :task/status :draft]
    :retract [[?e :task/status :draft]] :assert [[?e $attr $next]]
    :max-work $work :max-writes $writes])";
const STATUS: &str = "(query [:find ?s :where [?e :task/status ?s] :order-by [?s]])";

fn value(value: MiniGrafValue) -> MiniGrafBindValue {
    MiniGrafBindValue::Value { value }
}

fn bindings(work: i64, writes: i64) -> HashMap<String, MiniGrafBindValue> {
    HashMap::from([
        (
            "attr".into(),
            value(MiniGrafValue::Keyword {
                value: ":task/status".into(),
            }),
        ),
        (
            "next".into(),
            value(MiniGrafValue::Keyword {
                value: ":ready".into(),
            }),
        ),
        ("work".into(), value(MiniGrafValue::Int64 { value: work })),
        (
            "writes".into(),
            value(MiniGrafValue::Int64 { value: writes }),
        ),
    ])
}

fn rows(json: String) -> serde_json::Value {
    serde_json::from_str::<serde_json::Value>(&json).expect("JSON")["results"].clone()
}

fn error<T>(result: Result<T, MiniGrafError>, code: &str) {
    let e = result.err().expect("expected error");
    assert!(
        e.to_string().contains(&format!("[{code}]")),
        "expected {code}: {e}"
    );
}

#[test]
fn update_forwarding_and_command_boundary() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    error(db.execute(UPDATE.into()), "API-028");
    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:a :task/status :draft]])".into())
        .expect("stage");
    error(tx.execute(UPDATE.into()), "API-010");
    error(
        tx.execute("(query [:find ?e :where [?e :n $n]])".into()),
        "API-010",
    );
    for command in [
        "(transact [[:a :n 1]])",
        "(retract [[:a :n 1]])",
        "(rule [(r ?e) [?e :n 1]])",
    ] {
        error(tx.execute_with(command.into(), HashMap::new()), "API-029");
    }
    assert_eq!(
        tx.execute_with(UPDATE.into(), bindings(1000, 2))
            .expect("update"),
        r#"{"ok":true}"#
    );
    assert_eq!(
        rows(
            tx.execute_with(STATUS.into(), HashMap::new())
                .expect("query")
        ),
        serde_json::json!([[":ready"]])
    );
    tx.rollback().expect("rollback");
}

fn staged() -> (Arc<MiniGrafDb>, Arc<MiniGrafWriteTransaction>) {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let tx = db.begin_write().expect("begin");
    tx.execute(
        "(transact [[:a :task/status :draft] [:b :task/status :draft] [:c :task/status :draft]])"
            .into(),
    )
    .expect("stage");
    (db, tx)
}

#[test]
fn update_errors_are_atomic_and_retryable() {
    let (_db, tx) = staged();
    let before = rows(tx.execute(STATUS.into()).expect("before"));
    for (work, writes, code) in [
        (0, 6, "QRY-016"),
        (1000, 0, "QRY-017"),
        (1000, 5, "QRY-017"),
        (-1, 6, "PRS-115"),
    ] {
        error(tx.execute_with(UPDATE.into(), bindings(work, writes)), code);
        assert_eq!(rows(tx.execute(STATUS.into()).expect("unchanged")), before);
    }
    for (statement, code) in [
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :n ?v]] :retract [[?e :n ?v]] :max-work 1000 :max-writes 0])",
            "QRY-018",
        ),
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :db/valid-from ?v]] :max-work 1000 :max-writes 10])",
            "QRY-020",
        ),
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :n ?v]] :max-work 1000])",
            "PRS-127",
        ),
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :n ?missing]] :max-work 1000 :max-writes 10])",
            "PRS-129",
        ),
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :n ?v]] :valid-to \"2000-01-01\" :max-work 1000 :max-writes 10])",
            "API-019",
        ),
        (
            "(update [:where [?e :task/status ?v] :assert [[?e :n ?v]] :query-memory-limit 1 :max-work 1000 :max-writes 10])",
            "API-025",
        ),
    ] {
        error(tx.execute_with(statement.into(), HashMap::new()), code);
        assert_eq!(rows(tx.execute(STATUS.into()).expect("unchanged")), before);
        assert_eq!(
            rows(
                tx.execute("(query [:find ?v :where [?e :n ?v]])".into())
                    .expect("no partial writes")
            ),
            serde_json::json!([])
        );
    }
    error(tx.execute_with(UPDATE.into(), HashMap::new()), "API-022");
    let mut wrong = bindings(1000, 6);
    wrong.insert(
        "attr".into(),
        value(MiniGrafValue::Text {
            value: ":task/status".into(),
        }),
    );
    error(tx.execute_with(UPDATE.into(), wrong), "API-024");
    for wrong in [
        value(MiniGrafValue::Float64 { value: 1.0 }),
        value(MiniGrafValue::Bool { value: true }),
        MiniGrafBindValue::Timestamp { value: 1 },
        MiniGrafBindValue::TxCount { value: 1 },
    ] {
        let mut b = bindings(1000, 6);
        b.insert("work".into(), wrong);
        error(tx.execute_with(UPDATE.into(), b), "API-024");
    }
    assert_eq!(rows(tx.execute(STATUS.into()).expect("unchanged")), before);
    tx.execute_with(UPDATE.into(), bindings(i64::MAX, i64::MAX))
        .expect("retry; caps saturate on 32-bit");
    tx.commit().expect("commit");
    assert_eq!(
        rows(_db.execute(STATUS.into()).expect("committed")),
        serde_json::json!([[":ready"], [":ready"], [":ready"]])
    );
}

#[test]
fn update_snapshot_and_empty_commit() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let before = db.current_tx_count().expect("count");
    let tx = db.begin_write().expect("begin");
    tx.execute_with(
        "(update [:where [?e :absent ?v] :assert [[?e :n ?v]] :max-work 0 :max-writes 0])".into(),
        HashMap::new(),
    )
    .expect("empty");
    tx.commit().expect("commit");
    assert_eq!(db.current_tx_count().expect("count"), before);
    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:e :n 1] [:e :n 2]])".into())
        .expect("earlier staging");
    tx.execute("(update [:where [?e :n ?v] [(+ ?v 10) ?next] :retract [[?e :n ?v]] :assert [[?e :n ?next]] :max-work 1000 :max-writes 4])".into()).expect("snapshot");
    assert_eq!(
        rows(
            tx.execute_with(
                "(query [:find ?v :where [:e :n ?v] :order-by [?v]])".into(),
                HashMap::new()
            )
            .expect("query")
        ),
        serde_json::json!([[11], [12]])
    );
    tx.rollback().expect("rollback");
}

#[test]
fn update_bind_conversion_preserves_types_and_data() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:e :seed 1]])".into())
        .expect("stage");
    let uuid = "00000000-0000-0000-0000-000000000007";
    let values = [
        MiniGrafValue::Ref { value: uuid.into() },
        MiniGrafValue::Keyword {
            value: format!(":{uuid}"),
        },
        MiniGrafValue::Text { value: uuid.into() },
        MiniGrafValue::Text {
            value: "\"]) (transact [[:evil :n 1]])".into(),
        },
        MiniGrafValue::Int64 { value: 7 },
        MiniGrafValue::Float64 { value: 2.5 },
        MiniGrafValue::Bool { value: true },
        MiniGrafValue::Null,
        MiniGrafValue::Set {
            value: vec![MiniGrafValue::Int64 { value: 1 }],
        },
    ];
    for (index, v) in values.iter().enumerate() {
        let b = HashMap::from([("v".into(), value(v.clone()))]);
        tx.execute_with(
            "(update [:where [?e :seed 1] :assert [[?e :value $v]] :max-work 100 :max-writes 1])"
                .into(),
            b.clone(),
        )
        .expect("typed update");
        assert_eq!(
            rows(
                tx.execute_with("(query [:find ?e :where [?e :value $v]])".into(), b)
                    .expect("typed equality")
            )
            .as_array()
            .expect("rows")
            .len(),
            if index == 1 { 2 } else { 1 },
            "value index {index}"
        );
    }
    for (predicate, count) in [("ref?", 1), ("keyword?", 1)] {
        assert_eq!(
            rows(
                tx.execute(format!(
                    "(query [:find ?v :where [?e :value ?v] [({predicate} ?v)]])"
                ))
                .expect("type predicate")
            )
            .as_array()
            .expect("rows")
            .len(),
            count
        );
    }
    assert_eq!(
        rows(
            tx.execute("(query [:find ?v :where [?e :value ?v]])".into())
                .expect("all types")
        )
        .as_array()
        .expect("rows")
        .len(),
        9
    );
    let IncomingRefs::Complete { links, .. } =
        tx.incoming_refs(uuid.into(), 1, 100).expect("incoming")
    else {
        panic!("complete");
    };
    assert_eq!(links.len(), 1);
    assert_eq!(links[0].attribute, ":value");
    tx.commit().expect("commit");
    let log = db
        .fact_log(FactFilter {
            attributes: Some(vec![":value".into()]),
            ..FactFilter::default()
        })
        .expect("log");
    let records = log.next_batch(100).expect("batch").expect("records");
    assert_eq!(records.len(), values.len());
    for expected in values {
        assert!(
            records.iter().any(|record| record.value == expected),
            "stored variant"
        );
    }
}

#[test]
fn update_finished_precedes_invalid_input() {
    let (_db, tx) = staged();
    tx.rollback().expect("rollback");
    let invalid = HashMap::from([(
        "bad".into(),
        MiniGrafBindValue::Entity {
            uuid: "invalid".into(),
        },
    )]);
    error(tx.execute_with("invalid".into(), invalid), "API-018");
    error(tx.execute(UPDATE.into()), "API-018");
}

#[derive(Default)]
struct Callback {
    tx: Mutex<Option<Arc<MiniGrafWriteTransaction>>>,
    calls: std::sync::atomic::AtomicUsize,
}

impl MiniGrafPredicate for Callback {
    fn test(&self, _value: MiniGrafValue) -> Result<bool, MiniGrafUdfError> {
        self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        if let Some(tx) = self.tx.lock().expect("tx").as_ref() {
            error(tx.execute("invalid".into()), "INT-001");
            error(
                tx.execute_with(
                    "invalid".into(),
                    HashMap::from([(
                        "bad".into(),
                        MiniGrafBindValue::Entity {
                            uuid: "invalid".into(),
                        },
                    )]),
                ),
                "INT-001",
            );
            error(tx.incoming_refs("invalid".into(), -1, -1), "INT-001");
            error(tx.commit(), "INT-001");
            error(tx.rollback(), "INT-001");
        }
        Ok(true)
    }
}

#[test]
fn update_udf_through_rule_is_not_invoked() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let udf = Arc::new(Callback::default());
    db.register_predicate("callback?".into(), udf.clone())
        .expect("register");
    db.execute("(rule [(r ?e ?v) [?e :task/status ?v] [(callback? ?v)]])".into())
        .expect("rule");
    let tx = db.begin_write().expect("begin");
    tx.execute("(transact [[:a :task/status :draft]])".into())
        .expect("stage");
    error(
        tx.execute_with(
            "(update [:where (r ?e ?v) :assert [[?e :n ?v]] :max-work 100 :max-writes 1])".into(),
            HashMap::new(),
        ),
        "QRY-019",
    );
    assert_eq!(udf.calls.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert_eq!(
        rows(tx.execute(STATUS.into()).expect("unchanged")),
        serde_json::json!([[":draft"]])
    );
    tx.execute_with(UPDATE.into(), bindings(1000, 2))
        .expect("retry");
    tx.commit().expect("commit");
}

#[test]
fn update_query_reentry_both_entry_points() {
    let (send, recv) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let (db, tx) = staged();
        let udf = Arc::new(Callback::default());
        *udf.tx.lock().expect("tx") = Some(tx.clone());
        db.register_predicate("callback?".into(), udf.clone())
            .expect("register");
        let q = "(query [:find ?s :where [?e :task/status ?s] [(callback? ?s)]])";
        assert_eq!(
            rows(tx.execute(q.into()).expect("execute"))
                .as_array()
                .expect("rows")
                .len(),
            3
        );
        assert_eq!(
            rows(
                tx.execute_with(q.into(), HashMap::new())
                    .expect("execute_with")
            )
            .as_array()
            .expect("rows")
            .len(),
            3
        );
        assert_eq!(udf.calls.load(std::sync::atomic::Ordering::SeqCst), 6);
        *udf.tx.lock().expect("tx") = None;
        tx.execute_with(UPDATE.into(), bindings(1000, 6))
            .expect("usable");
        tx.commit().expect("commit");
        send.send(()).expect("done");
    });
    recv.recv_timeout(std::time::Duration::from_secs(10))
        .expect("no callback deadlock");
}

#[test]
fn update_promotes_chunked_transaction_and_reopens() {
    let dir = std::env::temp_dir().join(format!("minigraf_update_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("directory");
    let path = dir.join("promote.graph").to_string_lossy().into_owned();
    {
        let db = MiniGrafDb::open(path.clone()).expect("open");
        let tx = db
            .begin_write_with(TxOptions {
                chunk_facts: Some(4),
                synchronous: None,
            })
            .expect("begin");
        tx.execute("(transact [[:a :task/status :draft] [:b :task/status :draft] [:c :task/status :draft]])".into()).expect("below threshold");
        tx.execute_with(UPDATE.into(), bindings(1000, 6))
            .expect("promotes");
        tx.commit().expect("commit");
    }
    {
        let db = MiniGrafDb::open(path).expect("reopen");
        assert_eq!(
            rows(db.execute(STATUS.into()).expect("persisted")),
            serde_json::json!([[":ready"], [":ready"], [":ready"]])
        );
        let tx = db.begin_write().expect("begin");
        tx.execute("(update [:where [?e :task/status :ready] :retract [[?e :task/status :ready]] :max-work 1000 :max-writes 3])".into()).expect("literal");
        tx.rollback().expect("rollback");
        assert_eq!(
            rows(db.execute(STATUS.into()).expect("rolled back")),
            serde_json::json!([[":ready"], [":ready"], [":ready"]])
        );
    }
    std::fs::remove_dir_all(dir).expect("cleanup");
}

#[test]
fn update_query_accepts_entity_and_temporal_bind_forms() {
    let db = MiniGrafDb::open_in_memory().expect("open");
    let id = "00000000-0000-0000-0000-000000000007";
    db.execute(format!("(transact [[#uuid \"{id}\" :n 7]])"))
        .expect("setup");
    let tx = db.begin_write().expect("begin");
    for (query, bind) in [
        (
            "(query [:find ?n :where [$slot :n ?n]])",
            MiniGrafBindValue::Entity { uuid: id.into() },
        ),
        (
            "(query [:find ?n :as-of $slot :where [?e :n ?n]])",
            MiniGrafBindValue::TxCount { value: 1 },
        ),
        (
            "(query [:find ?n :as-of $slot :where [?e :n ?n]])",
            MiniGrafBindValue::Timestamp { value: i64::MAX },
        ),
        (
            "(query [:find ?n :valid-at $slot :where [?e :n ?n]])",
            MiniGrafBindValue::AnyValidTime,
        ),
    ] {
        assert_eq!(
            rows(
                tx.execute_with(query.into(), HashMap::from([("slot".into(), bind)]))
                    .expect("bind form")
            ),
            serde_json::json!([[7]])
        );
    }
    error(
        tx.execute_with(
            "(query [:find ?n :where [?e $attr ?n]])".into(),
            HashMap::from([(
                "attr".into(),
                value(MiniGrafValue::Keyword { value: ":n".into() }),
            )]),
        ),
        "API-023",
    );
    error(
        tx.execute_with(
            "invalid".into(),
            HashMap::from([(
                "bad".into(),
                MiniGrafBindValue::Entity {
                    uuid: "invalid".into(),
                },
            )]),
        ),
        "API-017",
    );
    error(
        tx.execute_with(
            "invalid".into(),
            HashMap::from([(
                "bad".into(),
                value(MiniGrafValue::Set {
                    value: vec![MiniGrafValue::Set { value: vec![] }],
                }),
            )]),
        ),
        "API-021",
    );
    tx.rollback().expect("rollback");
}

#[test]
fn update_memory_failure_preserves_earlier_staging() {
    let dir = std::env::temp_dir().join(format!("minigraf_update_memory_{}", std::process::id()));
    std::fs::create_dir_all(&dir).expect("directory");
    {
        let db = MiniGrafDb::open_with_options(
            dir.join("g.graph").to_string_lossy().into_owned(),
            OpenOptions {
                allow_overrides: Some(vec![Overridable::QueryMemoryLimit]),
                ..OpenOptions::default()
            },
        )
        .expect("open");
        let tx = db.begin_write().expect("begin");
        tx.execute("(transact [[:e :n 1] [:e :n 2] [:e :n 3]])".into())
            .expect("stage");
        error(tx.execute_with("(update [:where [?e :n ?v] :assert [[?e :copy ?v]] :max-work 1000 :max-writes 3 :query-memory-limit 1])".into(), HashMap::new()), "QRY-012");
        assert_eq!(
            rows(
                tx.execute("(query [:find ?v :where [:e :copy ?v]])".into())
                    .expect("no effect")
            ),
            serde_json::json!([])
        );
        assert_eq!(
            rows(
                tx.execute("(query [:find ?v :where [:e :n ?v] :order-by [?v]])".into())
                    .expect("earlier writes")
            ),
            serde_json::json!([[1], [2], [3]])
        );
        tx.execute_with(
            "(update [:where [?e :n ?v] :assert [[?e :copy ?v]] :max-work 1000 :max-writes 3])"
                .into(),
            HashMap::new(),
        )
        .expect("retry");
        tx.commit().expect("commit");
    }
    std::fs::remove_dir_all(dir).expect("cleanup");
}
