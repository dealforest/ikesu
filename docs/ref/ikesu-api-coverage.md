# ikesu のソケット API とherdr スキーマの対応

ikesu のソケット API の全メソッドについて、herdr のスキーマ（`docs/ref/herdr-api-schema.json`）にあるか、サーバーが実装しているか、どこに書いてあるか、どの試験が名前を使っているかを示す。

表は `internal/api` の `Method*` 定数と、herdr スキーマの全リクエストメソッドを合わせたもの。「Implemented」は、`internal/server` の試験以外のソースが定数（`api.MethodX`）かメソッド名の文字列を使っているかで決める。使っていないメソッドには、サーバーが `unknown_method` を返す。「Documented」は herdr スキーマと、`SPEC.md`・`docs/ref/*.md` のうちメソッド名をそのまま書いているもの。「Tests」はメソッド名か定数を書いている試験ファイルで、`internal/server` を先に最大2つ挙げ、残りの数を括弧で示す。名前を書いていることだけを示し、振る舞いを確かめている保証ではない。

`TestAPICoverageDocListsEveryMethod`（`internal/api/api_coverage_test.go`）が、表のメソッド・定数・スキーマ・実装の列と下の2つの一覧をコードから求めて照合し、食い違うと失敗する。「Documented」と「Tests」に挙げたファイルがメソッド名を書いていることも確かめる。表は次で作り直す。

```sh
UPDATE_API_COVERAGE=1 go test ./internal/api -run TestAPICoverageDocListsEveryMethod
```

## 全メソッド

<!-- api-coverage:table:begin -->
| Method | Go constant | herdr schema | Implemented | Documented | Tests |
|---|---|---|---|---|---|
| `agent.explain` | `MethodAgentExplain` | yes | yes | herdr schema | `internal/server/agent_explain_test.go` |
| `agent.focus` | `MethodAgentFocus` | yes | yes | herdr schema | `internal/server/spec_restore_target_test.go` |
| `agent.get` | `MethodAgentGet` | yes | yes | herdr schema | `internal/server/claude_session_owner_test.go` |
| `agent.list` | `MethodAgentList` | yes | yes | herdr schema | `internal/server/agent_view_test.go`, `internal/server/claude_session_owner_test.go` |
| `agent.prompt` | `MethodAgentPrompt` | yes | yes | herdr schema | `internal/server/api_disconnect_test.go`, `internal/server/timeout_ms_test.go` |
| `agent.read` | `MethodAgentRead` | yes | yes | herdr schema | — |
| `agent.rename` | `MethodAgentRename` | yes | yes | herdr schema | `internal/server/agent_attach_test.go`, `internal/server/agent_explain_test.go` (+2) |
| `agent.restore` | `MethodAgentRestore` | yes | yes | herdr schema | `internal/server/endpoint_restore_test.go`, `internal/server/restore_review_test.go` (+2) |
| `agent.send` | `MethodAgentSend` | yes | yes | herdr schema | `internal/server/screen_stability_test.go` |
| `agent.start` | `MethodAgentStart` | yes | yes | herdr schema, `SPEC.md`, `docs/ref/focus-selection.md` | `internal/server/agent_path_test.go`, `internal/server/agy_shell_start_test.go` (+2) |
| `agent.view.clear` | — | yes | yes | herdr schema | `internal/server/agent_view_test.go`, `internal/server/stopping_api_test.go` |
| `agent.view.set` | — | yes | yes | herdr schema | `internal/server/agent_view_test.go` |
| `browser.close` | `MethodBrowserClose` | no | yes | — | `internal/server/browser_right_sidebar_test.go`, `internal/server/browser_test.go` (+2) |
| `browser.open` | `MethodBrowserOpen` | no | yes | — | `internal/server/browser_right_sidebar_test.go`, `internal/server/browser_test.go` (+2) |
| `browser.reload` | `MethodBrowserReload` | no | yes | — | `internal/server/browser_test.go`, `internal/server/caller_scope_test.go` (+1) |
| `browser.side` | `MethodBrowserSide` | no | yes | — | `internal/server/browser_test.go`, `internal/server/caller_scope_test.go` (+1) |
| `browser.status` | `MethodBrowserStatus` | no | yes | — | `internal/server/browser_right_sidebar_test.go`, `internal/server/browser_test.go` (+2) |
| `browser.sync` | `MethodBrowserSync` | no | yes | `SPEC.md` | `internal/server/browser_right_sidebar_test.go`, `internal/server/browser_test.go` (+1) |
| `browser.url` | `MethodBrowserURL` | no | yes | — | `internal/server/browser_right_sidebar_test.go`, `internal/server/browser_test.go` (+2) |
| `client.view.list` | `MethodClientViewList` | no | yes | `SPEC.md`, `docs/ref/client-view-api.md` | `internal/client/approval_integration_test.go`, `tests/e2e/multi_client_size_lifecycle_test.go` |
| `client.window_title.clear` | — | yes | no | herdr schema | — |
| `client.window_title.set` | — | yes | no | herdr schema | — |
| `decision.answer` | `MethodDecisionAnswer` | no | yes | — | `internal/server/decision_projection_test.go`, `internal/server/decision_watch_brief_test.go` (+14) |
| `decision.cancel` | `MethodDecisionCancel` | no | yes | — | `internal/server/decision_attention_test.go`, `internal/server/decision_projection_test.go` (+3) |
| `decision.create` | `MethodDecisionCreate` | no | yes | — | `internal/server/decision_attention_test.go`, `internal/server/decision_projection_test.go` (+20) |
| `decision.get` | `MethodDecisionGet` | no | yes | — | `internal/server/decision_reach_test.go`, `internal/server/decisions_test.go` (+7) |
| `decision.guard-approved` | `MethodDecisionGuardApproved` | no | yes | — | `tests/e2e/guard_runtime_reason_test.go` |
| `decision.guard-revoke` | `MethodDecisionGuardRevoke` | no | yes | — | — |
| `decision.list` | `MethodDecisionList` | no | yes | — | `internal/server/decision_details_test.go`, `internal/server/decision_read_offloop_test.go` (+18) |
| `decision.reach` | `MethodDecisionReach` | no | yes | — | `internal/server/decision_reach_test.go`, `internal/server/guard_desktop_test.go` |
| `decision.wait` | `MethodDecisionWait` | no | yes | — | `internal/server/decision_shutdown_test.go`, `internal/server/decisions_test.go` (+3) |
| `events.subscribe` | `MethodEventsSubscribe` | yes | yes | herdr schema, `SPEC.md`, `docs/ref/client-view-api.md` | `internal/server/decisions_test.go`, `internal/server/events_subscribe_deadline_test.go` (+3) |
| `events.wait` | `MethodEventsWait` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go`, `internal/server/pane_metadata_test.go` (+1) |
| `guard.approver` | `MethodGuardApprover` | no | yes | `SPEC.md` | `internal/server/guard_approver_test.go`, `internal/server/guard_desktop_test.go` (+1) |
| `guard.bridge-ensure` | `MethodGuardBridgeEnsure` | no | yes | — | `internal/cli/upgrade_bridge_stop_test.go`, `tests/e2e/bridge_upgrade_test.go` |
| `guard.bridge-status` | `MethodGuardBridgeStatus` | no | yes | — | `internal/cli/upgrade_bridge_stop_test.go`, `tests/e2e/guard_space_grants_test.go` |
| `guard.grants` | `MethodGuardGrants` | no | yes | — | `internal/server/guard_desktop_test.go`, `tests/e2e/guard_space_grants_test.go` |
| `guard.identity` | `MethodGuardIdentity` | no | yes | — | `internal/server/guard_reload_barrier_test.go`, `tests/e2e/guard_outside_pane_test.go` |
| `layout.apply` | `MethodLayoutApply` | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/handlers_layout_test.go` (+2) |
| `layout.export` | `MethodLayoutExport` | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/handlers_layout_test.go` (+1) |
| `layout.set_split_ratio` | `MethodLayoutSetSplitRatio` | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/handlers_layout_test.go` |
| `msg.history` | `MethodMsgHistory` | yes | yes | herdr schema | — |
| `msg.inbox` | `MethodMsgInbox` | yes | yes | herdr schema | — |
| `msg.rooms` | `MethodMsgRooms` | yes | yes | herdr schema | — |
| `msg.send` | `MethodMsgSend` | yes | yes | herdr schema | `internal/server/db_next_use_test.go`, `internal/server/mail_delta_test.go` (+1) |
| `notification.show` | `MethodNotificationShow` | yes | yes | herdr schema | `internal/server/notification_fix_test.go`, `internal/server/notification_show_test.go` |
| `pane.agent.start` | — | yes | no | herdr schema | — |
| `pane.arrange` | `MethodPaneArrange` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go` |
| `pane.clear_agent_authority` | — | yes | no | herdr schema | — |
| `pane.close` | `MethodPaneClose` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/db_next_use_test.go` (+9) |
| `pane.command.execute` | — | yes | yes | herdr schema | `internal/server/handlers_popup_test.go`, `internal/server/plugins_test.go` (+1) |
| `pane.copy_motion` | `MethodPaneCopyMotion` | yes | yes | herdr schema | `internal/server/handlers_copy_test.go`, `internal/copybuf/copybuf_test.go` |
| `pane.copy_search` | `MethodPaneCopySearch` | yes | yes | herdr schema | `internal/server/handlers_copy_test.go` |
| `pane.current` | `MethodPaneCurrent` | yes | yes | herdr schema | `internal/server/api_test.go` |
| `pane.edges` | `MethodPaneEdges` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go` |
| `pane.focus` | `MethodPaneFocus` | yes | yes | herdr schema | `internal/server/api_test.go` |
| `pane.focus_direction` | `MethodPaneFocusDir` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go` |
| `pane.get` | `MethodPaneGet` | yes | yes | herdr schema | `internal/server/agy_shell_start_test.go`, `internal/server/api_test.go` (+11) |
| `pane.graphics.clear` | `MethodPaneGraphicsClear` | yes | yes | herdr schema | `internal/server/graphics_api_test.go`, `internal/server/graphics_stream_test.go` |
| `pane.graphics.info` | `MethodPaneGraphicsInfo` | yes | yes | herdr schema | `internal/server/graphics_api_test.go`, `internal/server/graphics_file_protocol_test.go` (+1) |
| `pane.graphics.set` | `MethodPaneGraphicsSet` | yes | yes | herdr schema | `internal/server/graphics_api_test.go`, `internal/server/graphics_resize_receipt_test.go` (+1) |
| `pane.graphics.stream` | `MethodPaneGraphicsStream` | no | yes | — | `internal/server/graphics_api_test.go`, `internal/server/graphics_file_protocol_test.go` (+1) |
| `pane.layout` | `MethodPaneLayout` | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/handlers_layout_test.go` |
| `pane.list` | `MethodPaneList` | yes | yes | herdr schema | `internal/server/agent_path_test.go`, `internal/server/agy_shell_start_test.go` (+19) |
| `pane.move` | `MethodPaneMove` | yes | yes | herdr schema | `internal/server/focus_stability_test.go`, `internal/server/plugin_panes_test.go` (+3) |
| `pane.neighbor` | `MethodPaneNeighbor` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go` |
| `pane.process_info` | — | yes | no | herdr schema | — |
| `pane.read` | `MethodPaneRead` | yes | yes | herdr schema | `internal/server/agy_shell_start_test.go`, `internal/server/api_test.go` (+13) |
| `pane.release_agent` | — | yes | no | herdr schema | — |
| `pane.rename` | `MethodPaneRename` | yes | yes | herdr schema | `internal/server/api_disconnect_test.go`, `internal/server/api_test.go` (+2) |
| `pane.report_agent` | `MethodPaneReportAgent` | yes | yes | herdr schema | `internal/server/agent_attach_test.go`, `internal/server/agent_explain_test.go` (+38) |
| `pane.report_agent_session` | — | yes | no | herdr schema | — |
| `pane.report_metadata` | — | yes | yes | herdr schema | `internal/server/pane_metadata_test.go`, `tests/e2e/handoff_metadata_expiry_test.go` |
| `pane.resize` | `MethodPaneResize` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go`, `tests/e2e/kitty_test.go` (+1) |
| `pane.scroll` | `MethodPaneScroll` | yes | yes | herdr schema | — |
| `pane.scrollback.edit` | — | yes | no | herdr schema | — |
| `pane.selection.read` | — | yes | no | herdr schema | — |
| `pane.send_input` | `MethodPaneSendInput` | yes | yes | herdr schema | `internal/server/agent_view_test.go`, `internal/server/api_test.go` (+14) |
| `pane.send_keys` | `MethodPaneSendKeys` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/screen_stability_test.go` |
| `pane.send_text` | `MethodPaneSendText` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/import_herdr_test.go` (+6) |
| `pane.snapshot` | `MethodPaneSnapshot` | no | yes | — | `internal/cli/pane_snapshot_test.go` |
| `pane.split` | `MethodPaneSplit` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/caller_scope_test.go` (+24) |
| `pane.swap` | `MethodPaneSwap` | yes | yes | herdr schema | `internal/server/handlers_layout_test.go`, `tests/e2e/kitty_test.go` (+1) |
| `pane.wait_for_output` | `MethodPaneWaitForOutput` | yes | yes | herdr schema | `internal/server/api_disconnect_test.go`, `internal/server/graphics_file_protocol_test.go` (+4) |
| `pane.zoom` | `MethodPaneZoom` | yes | yes | herdr schema, `docs/ref/focus-selection.md` | `internal/server/graphics_surface_test.go`, `internal/server/handlers_layout_test.go` (+2) |
| `ping` | `MethodPing` | yes | yes | herdr schema | `internal/server/busy_ping_test.go`, `internal/server/handoff_commit_test.go` (+19) |
| `plugin.action.invoke` | — | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/plugins_test.go` |
| `plugin.action.list` | — | yes | yes | herdr schema | — |
| `plugin.disable` | — | yes | yes | herdr schema | `internal/server/plugin_api_order_test.go`, `internal/server/plugin_event_lock_test.go` (+2) |
| `plugin.enable` | — | yes | yes | herdr schema | `internal/server/plugin_api_order_test.go` |
| `plugin.link` | — | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/decisions_test.go` (+13) |
| `plugin.list` | — | yes | yes | herdr schema | `internal/server/stopping_api_test.go`, `tests/e2e/handoff_state_test.go` |
| `plugin.log.list` | — | yes | yes | herdr schema | `internal/server/decisions_test.go`, `internal/server/plugin_event_lock_test.go` (+3) |
| `plugin.pane.close` | — | yes | yes | herdr schema | `internal/server/plugin_panes_test.go` |
| `plugin.pane.focus` | — | yes | yes | herdr schema | `internal/server/focus_stability_test.go`, `internal/server/plugin_panes_test.go` (+1) |
| `plugin.pane.open` | — | yes | yes | herdr schema | `internal/server/caller_scope_test.go`, `internal/server/focus_stability_test.go` (+2) |
| `plugin.unlink` | — | yes | yes | herdr schema | `internal/server/plugin_api_order_test.go` |
| `popup.close` | — | yes | yes | herdr schema | `internal/server/handlers_popup_test.go`, `internal/server/plugin_panes_test.go` (+1) |
| `popup.get` | — | yes | yes | herdr schema | `internal/server/handlers_popup_test.go` |
| `popup.scroll` | — | yes | yes | herdr schema | `internal/server/handlers_popup_test.go` |
| `popup.selection.read` | — | yes | yes | herdr schema | — |
| `run.cancel` | `MethodRunCancel` | no | yes | — | `internal/server/mail_delta_test.go`, `tests/e2e/job_handoff_test.go` |
| `run.log.open` | — | yes | no | herdr schema | — |
| `run.start` | `MethodRunStart` | yes | yes | herdr schema, `SPEC.md`, `docs/ref/ikesu-run-api.md` | `internal/server/db_next_use_test.go`, `internal/server/endpoint_sidebar_plugins_test.go` (+9) |
| `server.agent_manifests` | — | yes | no | herdr schema | — |
| `server.live_handoff` | `MethodServerLiveHandoff` | yes | yes | herdr schema | `internal/server/db_next_use_test.go`, `internal/server/handlers_worktree_test.go` (+6) |
| `server.pane_history.get` | — | yes | no | herdr schema | — |
| `server.pane_history.set` | — | yes | no | herdr schema | — |
| `server.profile` | `MethodServerProfile` | no | yes | — | — |
| `server.reload_agent_manifests` | — | yes | no | herdr schema | — |
| `server.reload_config` | `MethodServerReloadConfig` | yes | yes | herdr schema | `internal/server/graphics_api_test.go`, `internal/server/guard_reload_barrier_test.go` (+3) |
| `server.restart` | `MethodServerRestart` | yes | yes | herdr schema | `internal/server/persist_test.go`, `internal/server/restore_test.go` (+1) |
| `server.runaway` | `MethodServerRunaway` | no | yes | — | `internal/client/runaway_test.go` |
| `server.stacks` | `MethodServerStacks` | no | yes | — | `internal/server/diagnostics_test.go` |
| `server.stop` | `MethodServerStop` | yes | yes | herdr schema, `SPEC.md` | `internal/server/agent_attach_test.go`, `internal/server/agent_explain_test.go` (+20) |
| `session.import_herdr` | `MethodSessionImportHerdr` | no | yes | — | `internal/server/import_herdr_test.go` |
| `session.snapshot` | — | yes | no | herdr schema | — |
| `sidebar.list` | `MethodSidebarList` | no | yes | — | `internal/server/sidebar_list_test.go` |
| `tab.close` | `MethodTabClose` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/last_close_api_test.go` |
| `tab.create` | `MethodTabCreate` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/caller_scope_test.go` (+9) |
| `tab.focus` | `MethodTabFocus` | yes | yes | herdr schema | `internal/server/api_test.go`, `tests/e2e/kitty_test.go` (+1) |
| `tab.get` | `MethodTabGet` | yes | yes | herdr schema | `internal/server/api_test.go` |
| `tab.list` | `MethodTabList` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/spawn_failure_api_test.go` (+1) |
| `tab.move` | — | yes | no | herdr schema | — |
| `tab.rename` | `MethodTabRename` | yes | yes | herdr schema | `internal/server/api_test.go` |
| `upgrade.start` | `MethodUpgradeStart` | no | yes | — | — |
| `workspace.close` | `MethodWorkspaceClose` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/browser_test.go` (+3) |
| `workspace.create` | `MethodWorkspaceCreate` | yes | yes | herdr schema | `internal/server/agent_attach_test.go`, `internal/server/agent_explain_test.go` (+33) |
| `workspace.duplicate` | `MethodWorkspaceDuplicate` | yes | yes | herdr schema | `internal/server/handlers_sidebar_test.go` |
| `workspace.focus` | `MethodWorkspaceFocus` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/handlers_popup_test.go` (+6) |
| `workspace.get` | `MethodWorkspaceGet` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/workspace_metadata_test.go` |
| `workspace.list` | `MethodWorkspaceList` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/server/browser_test.go` (+13) |
| `workspace.move` | — | yes | yes | herdr schema | `internal/server/endpoint_sidebar_api_test.go`, `internal/client/machine_order_test.go` (+1) |
| `workspace.rename` | `MethodWorkspaceRename` | yes | yes | herdr schema | `internal/server/api_test.go`, `internal/cli/pane_snapshot_test.go` (+1) |
| `workspace.report_metadata` | `MethodWorkspaceReportMetadata` | yes | yes | herdr schema | `internal/server/workspace_metadata_test.go` |
| `workspace.set_section` | `MethodWorkspaceSetSection` | yes | yes | herdr schema | `internal/server/endpoint_sidebar_api_test.go`, `internal/server/handlers_sidebar_test.go` (+1) |
| `worktree.create` | `MethodWorktreeCreate` | yes | yes | herdr schema | `internal/server/handlers_worktree_test.go`, `internal/client/prune_review_test.go` (+1) |
| `worktree.list` | `MethodWorktreeList` | yes | yes | herdr schema | `internal/server/handlers_worktree_test.go` |
| `worktree.open` | `MethodWorktreeOpen` | yes | yes | herdr schema | `internal/client/prune_review_test.go`, `internal/client/prune_workspaces_test.go` |
| `worktree.remove` | `MethodWorktreeRemove` | yes | yes | herdr schema | `internal/server/handlers_worktree_test.go`, `tests/e2e/worktree_handoff_order_test.go` |
<!-- api-coverage:table:end -->

## herdr スキーマにあり、ikesu が実装していないメソッド

どれも `unknown_method` を返す。

<!-- api-coverage:not-implemented:begin -->
- `client.window_title.set`: 端末の窓のタイトルを設定する（`title`）。
- `client.window_title.clear`: 設定した窓のタイトルを外す。
- `pane.agent.start`: 既存のペインで指定のエージェントを起動する（`pane_id`・`agent`）。
- `pane.clear_agent_authority`: 報告元（`source`）がペインのエージェント状態を報告する権限を外す。
- `pane.process_info`: ペインで動いているプロセスの情報を返す。CLI の `pane process-info` も無い。
- `pane.release_agent`: 報告元がペインのエージェントの報告を手放す。CLI の `pane release-agent` も無い。
- `pane.report_agent_session`: エージェントのセッション ID・保存先・開始の経緯を報告する。CLI の `pane report-agent-session` も無い。
- `pane.scrollback.edit`: ペインのスクロールバックをエディタで開く。
- `pane.selection.read`: ペインの選択範囲（`anchor`・`cursor`）の文字を読む。ポップアップ用の `popup.selection.read` は実装済み。
- `run.log.open`: ジョブのログを画面で開く（`job_id`）。CLI の `ikesu log <job_id>` はデータベースとログファイルを直接読む。
- `server.agent_manifests`: サーバーが読み込んだエージェント定義の一覧を返す。
- `server.reload_agent_manifests`: エージェント定義を読み込み直す。
- `server.pane_history.get`: ペインの履歴を保存する設定を返す。
- `server.pane_history.set`: ペインの履歴を保存するかを切り替える（`enabled`）。
- `session.snapshot`: セッション全体の状態をまとめて返す。
- `tab.move`: タブを並べ替える（`tab_id`・`insert_index`）。TUI のメニューとイベント `tab_moved` はあるが、RPC は無い。
<!-- api-coverage:not-implemented:end -->

## ikesu だけのメソッド（herdr スキーマに無い）

<!-- api-coverage:ikesu-only:begin -->
- `browser.open`: 付属のブラウザペインで URL かファイルを開く（`ikesu browser open`）。
- `browser.close`: 付属のブラウザペインを閉じる。
- `browser.side`: ブラウザペインを置く側を変える。
- `browser.url`: ブラウザペインに出している URL を返す。
- `browser.reload`: ブラウザペインを読み込み直す。
- `browser.status`: ブラウザペインの状態を返す。
- `browser.sync`: 指定したスペースの表示状態をサーバーに反映し、他のウィンドウの表示は変えない。
- `client.view.list`: 接続中の各端末が表示しているマシン・セッション・スペース・ペインを返す（`docs/ref/client-view-api.md`）。
- `decision.create`: 判断待ちを作る（`ikesu decision ask`）。
- `decision.get`: 判断待ちを1件返す。
- `decision.list`: 判断待ちの一覧を返す（`--status` で絞る）。
- `decision.wait`: 判断待ちが決まるまで接続を保って待つ。
- `decision.answer`: 判断待ちに答える。最初の回答だけが通る。
- `decision.cancel`: 判断待ちを取り消す。
- `decision.reach`: 回答窓口（Slack・Mac パネルなど）への届き具合を記録する。
- `decision.guard-approved`: guard の承認がこの実行に有効かを返す。
- `decision.guard-revoke`: 承認の後で中身が変わった判断待ちの承認を無効にする。
- `guard.identity`: 呼び出し元のプロセスに対応するペインとスペースを返す。
- `guard.grants`: guard の期間つき許可を一覧・追加・取り消す。
- `guard.approver`: ほかのマシンへ署名つきで承認を届ける approver の操作（呼び出し元がブリッジかの確認・マシンの ID・信頼する鍵の一覧・追加・削除）。
- `guard.bridge-status`: guard の判断待ちの中継の状態を返す。
- `guard.bridge-ensure`: guard の判断待ちの中継を起動する。
- `pane.graphics.stream`: ペインの画像の変化を接続を保って流す。
- `pane.snapshot`: ペインから直近のやり取りを取り出す、または引き継ぎ用にまとめる（`ikesu pane snapshot`）。
- `run.cancel`: 裏で動くジョブを止める（`ikesu run cancel`）。
- `server.profile`: サーバーの CPU プロファイルを指定の時間取り、状態フォルダへ書く。
- `server.stacks`: サーバーの全 goroutine のスタックを状態フォルダへ書く。
- `server.runaway`: 暴走の見張りの設定と、出た警告の一覧を返す。
- `session.import_herdr`: herdr v5 のセッションを取り込む（`ikesu session import-herdr`）。
- `sidebar.list`: サイドバープラグインの最新のキャッシュ結果を一覧で返す（`ikesu sidebar`）。
- `upgrade.start`: Homebrew の新版を入れ、保存マシンと手元のサーバーを順に入れ替えるジョブを始める。
<!-- api-coverage:ikesu-only:end -->

## ikesu だけの購読名

`events.subscribe` は herdr スキーマの購読名に加えて、`decision.created`・`decision.resolved`・`client.view_changed`・`browser.updated`・`pane.metadata_updated` を受け付ける（`internal/server/events.go` の `subscriptionKinds`）。`pane_output_changed` は herdr スキーマと同じく `events.wait` だけで使え、購読名は無い。サーバーが出すイベントに購読名があることは `TestEveryEmittedEventKindIsSubscribable` が確かめる。
