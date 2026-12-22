use super::*;

const MODEL: &str = "vendor/model-a";

fn provider() -> ExternalProvider {
    ExternalProvider {
        id: "relay".into(),
        name: "Relay".into(),
        base_url: reqwest::Url::parse("http://127.0.0.1:9/v1").unwrap(),
        key_file: PathBuf::from("/private/relay.key"),
        models: vec![
            ExternalModel::Codex(MODEL.into()),
            ExternalModel::Codex("vendor/missing".into()),
        ],
    }
}

fn listing() -> Value {
    json!({"object": "list", "data": [
        {"id": MODEL, "display_name": "Model A", "capabilities": {
            "endpoints": ["/v1/chat/completions", "/v1/responses"],
            "prompt_tokens": 200000, "output_tokens": 65536, "context_tokens": 265536,
            "reasoning_efforts": ["low", "medium", "high"],
            "input_modalities": ["text", "image"],
            "streaming": true, "tool_calls": true
        }},
        {"id": "vendor/other", "capabilities": {"endpoints": ["/v1/responses"], "prompt_tokens": 1}}
    ]})
}

fn rows<T: serde::de::DeserializeOwned>(table: Value) -> Vec<T> {
    serde_json::from_value(table).unwrap()
}

fn providers(state: &Path) -> Arc<ExternalProviders> {
    configured(state, vec![provider()])
}

#[tokio::test]
async fn claude_admission_requires_messages_and_never_enters_codex_fallback() {
    let state = tempfile::tempdir().unwrap();
    let mut configured_provider = provider();
    configured_provider.models = vec![ExternalModel::Routed {
        id: MODEL.into(),
        harness: Provider::Claude,
    }];
    let without_messages = project(&configured_provider, &listing()).unwrap();
    let directory = state.path().join(CATALOG_DIRECTORY);
    private_state::ensure_private_directory(&directory).unwrap();
    private_state::write_json(
        &directory.join("relay.json"),
        &json!({"models": without_messages}),
    )
    .unwrap();
    let providers = ExternalProviders::new(vec![configured_provider.clone()], state.path())
        .unwrap()
        .unwrap();
    assert!(providers.model_rows().is_empty());
    assert!(
        providers
            .claude_model(MODEL, true, None, false)
            .await
            .is_err()
    );
    let mut resume = json!({"threadId":"existing", "model":MODEL, "serviceTier":"fast", "serviceTierForTurn":"fast", "config":{"model_reasoning_effort":"xhigh"}});
    assert!(
        providers
            .admit("thread/resume", &mut resume, Some("relay"), None)
            .await
            .is_ok()
    );
    assert_eq!(resume["model"], MODEL);
    assert!(resume.get("serviceTier").is_none());
    assert!(resume.get("serviceTierForTurn").is_none());
    assert_eq!(resume["config"]["model_reasoning_effort"], "high");
    let mut supported = listing();
    supported["data"][0]["capabilities"]["endpoints"] = json!(["/v1/responses", "/v1/messages"]);
    let rows = project(&configured_provider, &supported).unwrap();
    private_state::write_json(&directory.join("relay.json"), &json!({"models": rows})).unwrap();
    let providers = ExternalProviders::new(vec![configured_provider], state.path())
        .unwrap()
        .unwrap();
    assert_eq!(providers.model_rows()[0]["agentProvider"], "claude");
    assert_eq!(
        providers
            .claude_model(MODEL, true, Some("high"), false)
            .await
            .unwrap()
            .unwrap()
            .1,
        200000
    );
    assert!(
        providers
            .claude_model(MODEL, true, Some("xhigh"), false)
            .await
            .is_err()
    );
    assert!(
        providers
            .claude_model(MODEL, true, None, true)
            .await
            .is_err()
    );
    assert!(
        providers
            .start_on_fallback(&mut json!({"model":"gpt-6-sol"}))
            .await
            .is_err()
    );
}

#[tokio::test]
async fn external_command_uses_only_the_selected_provider_credentials() {
    use std::os::unix::fs::PermissionsExt;
    let home = crate::providers::claude::settings::ClaudeSettings::isolated_for_test();
    let key = home.root_path().join("external-key");
    std::fs::write(&key, "external-secret").unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    let mut provider = provider();
    provider.key_file = key.clone();
    let route = crate::providers::claude::exec::Route::External {
        provider: Box::new(provider),
        model: MODEL.into(),
        context: 200000,
    };
    let command =
        crate::providers::claude::exec::command_on_route(&home.settings, &[], &route, None, None)
            .unwrap();
    let env = command
        .as_std()
        .get_envs()
        .filter_map(|(key, value)| {
            value.map(|value| {
                (
                    key.to_string_lossy().into_owned(),
                    value.to_string_lossy().into_owned(),
                )
            })
        })
        .collect::<std::collections::HashMap<_, _>>();
    assert!(!env.contains_key("ANTHROPIC_CUSTOM_HEADERS"));
    assert_eq!(env["ANTHROPIC_BASE_URL"], "http://127.0.0.1:9");
    assert_eq!(env["ANTHROPIC_AUTH_TOKEN"], "external-secret");
    assert_eq!(env["CLAUDE_CODE_MAX_CONTEXT_TOKENS"], "200000");
    assert_eq!(env["ANTHROPIC_DEFAULT_SONNET_MODEL"], MODEL);
    assert_eq!(env["CLAUDE_CODE_SUBAGENT_MODEL"], MODEL);
    assert!(!format!("{command:?}").contains("external-secret"));
    std::fs::write(key, "rotated-external-secret").unwrap();
    assert!(
        crate::providers::claude::exec::command_on_route(
            &home.settings,
            &[],
            &route,
            Some("example"),
            None,
        )
        .is_err()
    );
    let command =
        crate::providers::claude::exec::command_on_route(&home.settings, &[], &route, None, None)
            .unwrap();
    assert!(
        command
            .as_std()
            .get_envs()
            .any(|(key, value)| key == "ANTHROPIC_AUTH_TOKEN"
                && value.is_some_and(|value| value == "rotated-external-secret"))
    );
}

fn providers_behind_a_fallback(state: &Path) -> Arc<ExternalProviders> {
    let fallback = ExternalProvider {
        id: "backup".into(),
        name: "Backup".into(),
        models: vec![ExternalModel::Codex("backup/model-b".into())],
        ..provider()
    };
    configured(state, vec![fallback, provider()])
}

fn configured(state: &Path, providers: Vec<ExternalProvider>) -> Arc<ExternalProviders> {
    let directory = state.join(CATALOG_DIRECTORY);
    private_state::ensure_private_directory(&directory).unwrap();
    let models = project(&provider(), &listing()).unwrap();
    private_state::write_json(&directory.join("relay.json"), &json!({"models": models})).unwrap();
    ExternalProviders::new(providers, state).unwrap().unwrap()
}

#[test]
fn projection_uses_router_facts_and_generic_harness_defaults() {
    let models = project(&provider(), &listing()).unwrap();

    assert_eq!(models.len(), 1, "unlisted models are not offered");
    let model = &models[0];
    assert_eq!(model["slug"], MODEL);
    assert_eq!(model["display_name"], "Model A");
    assert_eq!(model["context_window"], 200000);
    assert_eq!(model["max_context_window"], 200000);
    assert_eq!(model["default_reasoning_level"], "medium");
    assert_eq!(
        model["supported_reasoning_levels"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    assert_eq!(model["input_modalities"], json!(["text", "image"]));
    assert_eq!(model["shell_type"], "unified_exec");
    assert_eq!(model["apply_patch_tool_type"], "freeform");
    assert_eq!(model["use_responses_lite"], false);
    for absent in [
        "comp_hash",
        "service_tiers",
        "additional_speed_tiers",
        "base_instructions",
        "model_messages",
    ] {
        assert!(model.get(absent).is_none(), "{absent}");
    }
}

#[test]
fn a_model_without_responses_or_a_prompt_cap_is_never_projected() {
    let mut listing = listing();
    listing["data"][0]["capabilities"]["endpoints"] = json!(["/v1/chat/completions"]);
    assert!(project(&provider(), &listing).is_err());

    let mut listing = self::listing();
    listing["data"][0]["capabilities"]
        .as_object_mut()
        .unwrap()
        .remove("prompt_tokens");
    assert!(project(&provider(), &listing).is_err());

    for capability in ["streaming", "tool_calls"] {
        let mut listing = self::listing();
        listing["data"][0]["capabilities"]
            .as_object_mut()
            .unwrap()
            .remove(capability);
        assert!(project(&provider(), &listing).is_err(), "{capability}");
    }
}

#[tokio::test]
async fn a_new_conversation_on_the_provider_gets_its_definition_and_catalog() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());
    let mut params = json!({"model": MODEL, "modelProvider": "relay", "config": {"model_reasoning_effort": "xhigh"}});

    assert!(
        external
            .admit("thread/start", &mut params, None, None)
            .await
            .unwrap()
    );

    let config = &params["config"];
    assert_eq!(config["model_reasoning_effort"], "high");
    assert_eq!(
        config["provider_model_catalog_json"],
        json!(state.path().join("external-models/relay.json"))
    );
    let definition = &config["model_providers.relay"];
    assert_eq!(definition["base_url"], "http://127.0.0.1:9/v1");
    assert_eq!(definition["wire_api"], "responses");
    assert_eq!(
        definition["auth"],
        json!({"command": "/bin/cat", "args": ["/private/relay.key"]})
    );
    assert_eq!(definition["capabilities"], json!({"web_search": false}));

    let mut by_model = json!({"model": MODEL});
    assert!(
        external
            .admit("thread/start", &mut by_model, None, None)
            .await
            .unwrap()
    );
    assert_eq!(
        by_model["modelProvider"], "relay",
        "the operator config names the model's provider"
    );
    let mut native = json!({"model": "gpt-x"});
    assert!(
        !external
            .admit("thread/start", &mut native, None, None)
            .await
            .unwrap()
    );
    assert!(native.get("modelProvider").is_none());
}

#[tokio::test]
async fn unsupported_selections_fail_instead_of_changing_provider() {
    let state = tempfile::tempdir().unwrap();
    let external = providers_behind_a_fallback(state.path());
    let foreign = json!({"mode": "default", "settings": {"model": "gpt-x"}});
    let ours = json!({"mode": "default", "settings": {"model": MODEL}});
    for (method, mut params, source, expected) in rows::<(String, Value, Option<String>, String)>(
        json!([
            ["thread/start", {"modelProvider": "relay"}, null, "Choose a Relay model"],
            ["thread/start", {"modelProvider": "relay", "model": "gpt-x"}, null, "not available on Relay"],
            ["thread/start", {"modelProvider": "relay", "model": MODEL, "serviceTier": "priority"}, null, "no service tiers"],
            ["thread/resume", {"modelProvider": "relay"}, "openai", "runs on ChatGPT"],
            ["thread/resume", {"modelProvider": "openai", "model": MODEL}, "relay", "runs on Relay"],
            ["thread/fork", {"modelProvider": "openai"}, "relay", "runs on Relay"],
            ["thread/fork", {"model": MODEL}, "openai", "runs on Relay"],
            ["turn/start", {"model": "gpt-x"}, "relay", "stays on Relay"],
            ["turn/start", {"collaborationMode": foreign}, "relay", "stays on Relay"],
            ["thread/settings/update", {"collaborationMode": foreign}, "relay", "stays on Relay"],
            ["turn/start", {"collaborationMode": ours}, "openai", "runs on Relay"],
            ["thread/settings/update", {"collaborationMode": ours}, "openai", "runs on Relay"],
            ["thread/settings/update", {"serviceTier": "priority"}, "relay", "no service tiers"],
            ["turn/start", {"serviceTierForTurn": "priority"}, "relay", "no service tiers"],
        ]),
    ) {
        params["threadId"] = json!("t");
        let error = external
            .admit(&method, &mut params, source.as_deref(), None)
            .await
            .unwrap_err();
        assert!(
            error.message.contains(&expected),
            "{method} {params}: {error:?}"
        );
    }

    for (method, mut params) in rows::<(String, Value)>(json!([
        ["turn/start", {"collaborationMode": ours}],
        ["thread/settings/update", {"collaborationMode": ours}],
        ["turn/start", {"serviceTier": "default"}],
        ["turn/start", {"serviceTierForTurn": "default"}],
    ])) {
        params["threadId"] = json!("t");
        params["model"] = json!(MODEL);
        assert!(
            !external
                .admit(&method, &mut params, Some("relay"), None)
                .await
                .unwrap(),
            "{method} {params}"
        );
    }
}

#[tokio::test]
async fn config_overrides_cannot_choose_the_provider_model_or_tier() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());
    for (method, source) in [
        ("thread/fork", Some("relay")),
        ("thread/resume", Some("relay")),
        ("thread/fork", Some("openai")),
        ("thread/start", None),
        ("turn/start", Some("relay")),
    ] {
        for config in [
            json!({"model_provider": "openai"}),
            json!({"model": "gpt-x"}),
            json!({"service_tier": "priority"}),
            json!({"profile": "other"}),
            json!({"model_providers.relay.base_url": "http://127.0.0.1:1/v1"}),
            json!({"model_providers": {"relay": {}}}),
            json!({"provider_model_catalog_json": "/tmp/catalog.json"}),
        ] {
            let mut params = json!({"threadId": "t", "model": MODEL, "config": config});
            let error = external
                .admit(method, &mut params, source, None)
                .await
                .unwrap_err();
            assert!(
                error.message.contains("use the request's own fields"),
                "{method} {config}"
            );
        }
    }

    let mut effort = json!({"threadId": "t", "config": {"model_reasoning_effort": "low"}});
    assert!(
        external
            .admit("thread/fork", &mut effort, Some("relay"), None)
            .await
            .unwrap()
    );
}

#[tokio::test]
async fn resumes_and_forks_keep_the_source_provider() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());
    for (method, mut params, source, configured, provider) in rows::<(
        String,
        Value,
        String,
        bool,
        Option<Value>,
    )>(json!([
        ["thread/resume", {"model": MODEL}, "relay", true, "relay"],
        ["thread/resume", {"model": MODEL, "modelProvider": null}, "relay", true, "relay"],
        ["thread/fork", {"model": MODEL}, "relay", true, null],
        ["thread/restart/recover", {"turnId": "u", "capability": "c"}, "relay", true, null],
        ["thread/fork", {"ephemeral": true, "experimentalPredictionMode": true}, "relay", false, null],
        ["thread/resume", {"model": "gpt-native"}, NATIVE_PROVIDER, false, null],
        ["thread/fork", {"model": "gpt-x"}, NATIVE_PROVIDER, false, null],
        ["thread/restart/recover", {"turnId": "u", "capability": "c"}, NATIVE_PROVIDER, false, null],
    ])) {
        params["threadId"] = json!("t");
        let changed = external
            .admit(&method, &mut params, Some(&source), None)
            .await
            .unwrap();
        assert_eq!(changed, configured, "{method} {params}");
        assert_eq!(
            params.get("modelProvider"),
            provider.as_ref(),
            "{method} {params}"
        );
        if configured {
            assert!(params["config"]["model_providers.relay"].is_object());
            assert!(params["config"]["provider_model_catalog_json"].is_string());
        } else {
            assert!(params.get("config").is_none(), "{method} {params}");
        }
    }
}

#[test]
fn only_selection_changes_need_the_threads_provider() {
    let nested = json!({"threadId": "t", "collaborationMode": {"settings": {"model": "m"}}});
    let effort = json!({"threadId": "t", "effort": "xhigh"});
    for (method, params, expected) in rows::<(String, Value, Option<String>)>(json!([
        ["thread/resume", {"threadId": "t"}, "t"],
        ["turn/start", {"threadId": "t", "input": []}, null],
        ["turn/start", {"threadId": "t", "model": "m"}, "t"],
        ["turn/start", nested, "t"],
        ["thread/settings/update", nested, "t"],
        ["turn/start", {"threadId": "t", "serviceTierForTurn": "priority"}, "t"],
        ["turn/start", effort, "t"],
        ["thread/settings/update", effort, "t"],
        ["turn/settings/update", effort, "t"],
        ["thread/fork", {"threadId": "claude_aaaaaaaa-1111-4222-8333-444444444444"}, null],
    ])) {
        assert_eq!(
            ExternalProviders::thread_to_inspect(&method, &params),
            expected,
            "{method} {params}"
        );
    }
}

#[tokio::test]
async fn history_lists_include_the_configured_providers_unless_a_filter_is_given() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());

    let mut list = json!({"limit": 5});
    assert!(
        external
            .admit("thread/list", &mut list, None, None)
            .await
            .unwrap()
    );
    assert_eq!(list["modelProviders"], json!(["openai", "relay"]));

    let mut filtered = json!({"modelProviders": ["openai"]});
    assert!(
        !external
            .admit("thread/list", &mut filtered, None, None)
            .await
            .unwrap()
    );
    assert_eq!(filtered["modelProviders"], json!(["openai"]));
}

#[test]
fn picker_rows_carry_the_provider_and_obsolete_catalogs_are_removed() {
    let state = tempfile::tempdir().unwrap();
    let directory = state.path().join(CATALOG_DIRECTORY);
    private_state::ensure_private_directory(&directory).unwrap();
    std::fs::write(directory.join("retired.json"), "{}").unwrap();
    let external = providers(state.path());

    assert!(!directory.join("retired.json").exists());
    let rows = external.model_rows();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["model"], MODEL);
    assert_eq!(rows[0]["modelProvider"], "relay");
    assert_eq!(rows[0]["modelProviderName"], "Relay");
    assert_eq!(rows[0]["defaultReasoningEffort"], "medium");
    assert_eq!(rows[0]["serviceTiers"], json!([]));

    drop(external);
    assert!(
        ExternalProviders::new(Vec::new(), state.path())
            .unwrap()
            .is_none()
    );
    assert!(
        !directory.exists(),
        "the catalog directory leaves with its configuration"
    );
}

#[test]
fn configuration_rejects_ambiguous_providers() {
    let mut duplicate = provider();
    duplicate.id = "other".into();
    assert!(
        validate(&[provider(), duplicate])
            .unwrap_err()
            .to_string()
            .contains("more than one")
    );

    let mut native = provider();
    native.id = "openai".into();
    assert!(validate(&[native]).is_err());

    for model in ["sonnet", "CLAUDE-SONNET-4-6"] {
        for harness in [Provider::Codex, Provider::Claude] {
            let mut ambiguous = provider();
            ambiguous.models = vec![ExternalModel::Routed {
                id: model.into(),
                harness,
            }];
            assert!(
                validate(&[ambiguous])
                    .unwrap_err()
                    .to_string()
                    .contains("conflicts with native Claude")
            );
        }
    }
}

#[tokio::test]
async fn a_new_fallback_conversation_takes_the_matching_or_first_model() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());
    let mut matching = json!({"model": "model-a", "serviceTier": "fast"});
    external.start_on_fallback(&mut matching).await.unwrap();
    assert_eq!(matching, json!({"model": MODEL, "modelProvider": "relay"}));

    let mut unmatched = json!({"model": "gpt-9", "config": {"model_reasoning_effort": "xhigh"},
        "collaborationMode": {"settings": {"model": "gpt-9"}}});
    external.start_on_fallback(&mut unmatched).await.unwrap();
    assert_eq!(
        unmatched,
        json!({"model": MODEL, "modelProvider": "relay",
            "config": {"model_reasoning_effort": "high"},
            "collaborationMode": {"settings": {"model": MODEL}}})
    );

    let mut chosen = json!({"model": "gpt-9", "modelProvider": "openai-compatible"});
    external.start_on_fallback(&mut chosen).await.unwrap();
    assert_eq!(chosen["model"], "gpt-9");

    let mut models = project(&provider(), &listing()).unwrap();
    models[0]["supported_reasoning_levels"] = json!([]);
    external.publish(&provider(), models).unwrap();
    let mut start =
        json!({"model": "gpt-9", "config": {"model_reasoning_effort": "xhigh", "other": true}});
    external.start_on_fallback(&mut start).await.unwrap();
    assert_eq!(start["config"], json!({"other": true}));
}

#[tokio::test]
async fn fallback_threads_map_native_model_tier_and_effort() {
    let state = tempfile::tempdir().unwrap();
    let external = providers(state.path());
    let updates = json!([
        "turn/start",
        "thread/settings/update",
        "turn/settings/update"
    ]);
    for (methods, before, mut after) in rows::<(Vec<String>, Value, Value)>(json!([
        [updates, {"model": "model-a", "serviceTier": "fast", "collaborationMode": {"settings": {"model": "model-a"}}},
            {"model": MODEL, "collaborationMode": {"settings": {"model": MODEL}}}],
        [["thread/resume"], {"model": "model-a", "serviceTier": "fast"}, {"model": MODEL, "modelProvider": "relay"}],
        [["thread/resume"], {"model": "gpt-9", "serviceTierForTurn": "fast"}, {"modelProvider": "relay"}],
        [["thread/fork", "turn/start", "thread/settings/update"], {"model": "gpt-9", "serviceTierForTurn": "fast"}, {}],
        [["turn/start"], {"serviceTier": "default"}, {}],
        [updates, {"effort": "xhigh"}, {"effort": "high"}],
        [["turn/start"], {"model": "model-a", "effort": "xhigh"}, {"model": MODEL, "effort": "high"}],
        [["turn/start"], {"model": "gpt-9", "effort": "xhigh"}, {"effort": "high"}],
        [["turn/start"], {"model": "model-a", "effort": "low"}, {"model": MODEL, "effort": "low"}],
        [["turn/start"], {"model": MODEL, "effort": "xhigh"}, {"model": MODEL, "effort": "high"}],
        [["turn/start"], {"collaborationMode": {"settings": {"model": "model-a", "reasoning_effort": "xhigh"}}},
            {"collaborationMode": {"settings": {"model": MODEL, "reasoning_effort": "high"}}}],
    ])) {
        after["threadId"] = json!("t");
        for method in &methods {
            let mut params = before.clone();
            params["threadId"] = json!("t");
            assert!(
                external
                    .admit(method, &mut params, Some("relay"), Some(MODEL))
                    .await
                    .unwrap(),
                "{method} {before}"
            );
            let config = params.as_object_mut().unwrap().remove("config");
            assert_eq!(
                config.is_some(),
                matches!(method.as_str(), "thread/resume" | "thread/fork"),
                "{method} {before}"
            );
            assert_eq!(params, after, "{method} {before}");
        }
    }

    let mut unmatched =
        json!({"threadId": "t", "collaborationMode": {"settings": {"model": "gpt-9"}}});
    let refusal = external
        .admit("turn/start", &mut unmatched, Some("relay"), None)
        .await
        .unwrap_err();
    assert!(refusal.message.contains("stays on Relay"));
}
