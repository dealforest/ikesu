# 信頼台帳

この要約は [正本の JSON](TRUST_LEDGER.json) から生成されます。

TCB と仮定が正しく、CI の assure ジョブが緑なら、対象の検査が通り、宣言された上限と実行件数が一致し、信頼台帳が入力と一致する。ASSUMPTIONS.md に挙げる保証外の性質は主張しない。

本番コードへの有界全数検査の適用は PR1 時点で 0 件（PR2 から）。配布4構成のうち linux/arm64 と darwin/amd64 は vet 未検査。

## 信頼する基盤

Go 1.27.5、スキーマ 2

| ゲート | 強制場所 |
| --- | --- |
| Lean: kernel audit and Go differential test (linux/amd64, darwin/arm64) | CI |
| assure-delta: base analyzer and regenerated PR merge ledger | CI |
| assure: analyzers, ledger, bounded checks, library race | CI |
| existing lint, pure-package race, fuzz, TLC, vulnerability scan | CI |
| full tests and full race | mini only |

基盤全体の SHA-256 は `b8b39a0fea96b6cfe06d62b85f4e661b6051cdf930b52b4c8456a83bba604796`。仮定の SHA-256 は `e8c1730a15acbd3ab179ad9d90bad858d2d87563bfb03f52e3593f45878bc140`。

- .github/workflows/ci.yml `8c1f486217390843240c77a5fe749767cf6d4f8917394fdcd3d31ea4f68ad74a`
- .golangci.yml `8b9fce3436cd6b4f3bb07f035e184c998430722819f4102854b8829fa8de97c0`
- docs/formal/lean/Audit.lean `f64f877493d67b988b9d37e8f35d81f0544f0c07174bc512251fbedb9a901949`
- docs/formal/lean/IkesuLayout.lean `9f0a209d249a66d8e6f047a209ffaad1b98f7c7b7d2bfd41be13cc6f7fd77128`
- docs/formal/lean/IkesuLayout/Float.lean `0c60afd4daaa7a9e1cd0662cfcd446a92542e061f5dc9ab9345c4c659ed75116`
- docs/formal/lean/IkesuLayout/Model.lean `2d24eaee2a478fd1012aa6b65982311b97898b5f049717e2e3b0a83bc3b9e98c`
- docs/formal/lean/IkesuLayout/Proofs/Functional.lean `b795c11c7cd89323ff5f5363f9cc35dbc025227115436278702e00f04d5e6997`
- docs/formal/lean/IkesuLayout/Proofs/Geometry.lean `50430f6303541b7dc64157e7a63de2d688e33cc623b35a9b5479f847ed0ebbaf`
- docs/formal/lean/IkesuLayout/Proofs/Operations.lean `33ff0c0391a7912d84910bf61dce9738598f46a9a9b8f2d618cc0e6f6aafbafa`
- docs/formal/lean/IkesuLayout/Proofs/Presets.lean `e14f478f585942f2035bcbf427cc824687ca39a7a2890a356275eaf1a2f0c83a`
- docs/formal/lean/IkesuLayout/Proofs/Remove.lean `df145dd607086a2e9cbf60f93af3eb7451015904e8e6491fc3bd56c417a1160f`
- docs/formal/lean/IkesuLayout/Proofs/Reorder.lean `a374e862e483e9932c640ea76114ab3c54bf795972c58a488522bf3ee72c6bb8`
- docs/formal/lean/IkesuLayout/Proofs/Split.lean `92e837f8d874c4f0a48e8634582503214972d8f0d71c05d87e8db54edc25c3c9`
- docs/formal/lean/IkesuLayout/Proofs/TileCheck.lean `f55d078191f5cc61da0a106b292aaca4c994c0350633ed6073ac344d80eb48c9`
- docs/formal/lean/IkesuLayout/Proofs/Tree.lean `0761af9791da420e1cd73771b38c0e288e29312f2ea463188dcdcc8652816376`
- docs/formal/lean/IkesuLayout/Spec.lean `ca03993002ebfbd57817aa78cdc0344c74997c0be28608b070aa0c52a08a0719`
- docs/formal/lean/Oracle.lean `d4eb9e2addf56b0cb73966f01822321de2a475a79d3426d9a42fe8269e6c9fe7`
- docs/formal/lean/lake-manifest.json `70c397c033252df0bcf3b5a5adda696b31621ac168f655a4343d1dd46e1d9ebf`
- docs/formal/lean/lakefile.toml `b0705275ecab5fbc53f2527f28c1cf3ee3bb3f42bb5b76d7069957fa8a1b63d6`
- docs/formal/lean/lean-toolchain `7dc000621e0046d1aada809e2b7177e64454645cf4c741e9daaf79c99ec2e7a2`
- go.mod `d4b54270f338bfd779015d12a7e46bbef7458c52e8b9f649e78c639492173b02`
- go.sum `d7df7ee2753ddf6b148b3d2bcabf1332fb58d7fbf51799fc2805006339c2edf7`
- scripts/assure.sh `305db196e75f0211852a44a3d55c705b646fa8af491edb49656aa7447a3ff8b4`
- scripts/test-go.py `f8f948e1009c2cf32ca79fe65c009bd5f7d0fadccbfd7c33b6fe5f772bf35f66`
- tools/assure/go.mod `251ff8c717a725160e85716cb428102597d179049114d05d0d3e23ad3d38b825`
- tools/assure/go.sum `08717fa3d648dbf05ce81bd0fe6e307b4555056689bf9e136221d5bd46146061`

<details><summary>基盤ハッシュのファイル一覧</summary>

- .github/workflows/assure-delta.yml
- .github/workflows/ci.yml
- .github/workflows/ikesu-app-release.yml
- .github/workflows/ikesu-release.yml
- .github/workflows/mac-dialog-release.yml
- .github/workflows/pages.yml
- .github/workflows/relay-deploy.yml
- .golangci.yml
- docs/formal/lean/Audit.lean
- docs/formal/lean/IkesuLayout.lean
- docs/formal/lean/IkesuLayout/Float.lean
- docs/formal/lean/IkesuLayout/Model.lean
- docs/formal/lean/IkesuLayout/Proofs/Functional.lean
- docs/formal/lean/IkesuLayout/Proofs/Geometry.lean
- docs/formal/lean/IkesuLayout/Proofs/Operations.lean
- docs/formal/lean/IkesuLayout/Proofs/Presets.lean
- docs/formal/lean/IkesuLayout/Proofs/Remove.lean
- docs/formal/lean/IkesuLayout/Proofs/Reorder.lean
- docs/formal/lean/IkesuLayout/Proofs/Split.lean
- docs/formal/lean/IkesuLayout/Proofs/TileCheck.lean
- docs/formal/lean/IkesuLayout/Proofs/Tree.lean
- docs/formal/lean/IkesuLayout/Spec.lean
- docs/formal/lean/Oracle.lean
- docs/formal/lean/lake-manifest.json
- docs/formal/lean/lakefile.toml
- docs/formal/lean/lean-toolchain
- go.mod
- go.sum
- internal/assure/checked/checked.go
- internal/assure/checked/checked_test.go
- internal/assure/contract/contract.go
- internal/assure/contract/contract_test.go
- internal/assure/contract/off.go
- internal/assure/contract/off_test.go
- internal/assure/contract/on.go
- internal/assure/contract/on_test.go
- internal/assure/guarded/guarded.go
- internal/assure/guarded/guarded_test.go
- internal/assure/proof/proof.go
- internal/assure/proof/proof_test.go
- internal/assure/proof/receipt.go
- internal/teststate/child_test.go
- internal/teststate/isolate.go
- internal/teststate/isolation_test.go
- internal/teststate/login_shell.go
- internal/teststate/main_test.go
- internal/teststate/parallel.go
- internal/teststate/parallel_test.go
- internal/teststate/require_type.go
- internal/teststate/state.go
- internal/teststate/state_test.go
- internal/teststate/typing_shell.go
- scripts/assure.sh
- scripts/test-go.py
- third_party/ansi/LICENSE
- third_party/ansi/ansi.go
- third_party/ansi/ascii.go
- third_party/ansi/background.go
- third_party/ansi/background_test.go
- third_party/ansi/c0.go
- third_party/ansi/c1.go
- third_party/ansi/charset.go
- third_party/ansi/clipboard.go
- third_party/ansi/clipboard_test.go
- third_party/ansi/color.go
- third_party/ansi/color_test.go
- third_party/ansi/ctrl.go
- third_party/ansi/cursor.go
- third_party/ansi/cwd.go
- third_party/ansi/cwd_test.go
- third_party/ansi/doc.go
- third_party/ansi/finalterm.go
- third_party/ansi/fixtures/UTF-8-demo.txt
- third_party/ansi/fixtures/demo.vte
- third_party/ansi/focus.go
- third_party/ansi/gen.go
- third_party/ansi/go.mod
- third_party/ansi/go.sum
- third_party/ansi/graphics.go
- third_party/ansi/graphics_test.go
- third_party/ansi/hyperlink.go
- third_party/ansi/hyperlink_test.go
- third_party/ansi/inband.go
- third_party/ansi/iterm2.go
- third_party/ansi/iterm2/file.go
- third_party/ansi/iterm2/file_test.go
- third_party/ansi/iterm2/iterm2_test.go
- third_party/ansi/keypad.go
- third_party/ansi/kitty.go
- third_party/ansi/kitty/decoder.go
- third_party/ansi/kitty/decoder_test.go
- third_party/ansi/kitty/encoder.go
- third_party/ansi/kitty/encoder_test.go
- third_party/ansi/kitty/graphics.go
- third_party/ansi/kitty/options.go
- third_party/ansi/kitty/options_test.go
- third_party/ansi/kitty/writer.go
- third_party/ansi/kitty/writer_test.go
- third_party/ansi/method.go
- third_party/ansi/method_test.go
- third_party/ansi/mode.go
- third_party/ansi/mode_deprecated.go
- third_party/ansi/mode_test.go
- third_party/ansi/modes.go
- third_party/ansi/mouse.go
- third_party/ansi/mouse_test.go
- third_party/ansi/notification.go
- third_party/ansi/notification_test.go
- third_party/ansi/palette.go
- third_party/ansi/palette_test.go
- third_party/ansi/parser.go
- third_party/ansi/parser/const.go
- third_party/ansi/parser/seq.go
- third_party/ansi/parser/transition_table.go
- third_party/ansi/parser_apc_test.go
- third_party/ansi/parser_csi_test.go
- third_party/ansi/parser_dcs_test.go
- third_party/ansi/parser_decode.go
- third_party/ansi/parser_decode_test.go
- third_party/ansi/parser_esc_test.go
- third_party/ansi/parser_handler.go
- third_party/ansi/parser_lazy_data_test.go
- third_party/ansi/parser_osc_test.go
- third_party/ansi/parser_string_utf8_test.go
- third_party/ansi/parser_sync.go
- third_party/ansi/parser_test.go
- third_party/ansi/passthrough.go
- third_party/ansi/passthrough_test.go
- third_party/ansi/paste.go
- third_party/ansi/progress.go
- third_party/ansi/progress_test.go
- third_party/ansi/reset.go
- third_party/ansi/screen.go
- third_party/ansi/sgr.go
- third_party/ansi/sgr_test.go
- third_party/ansi/sixel/.gitattributes
- third_party/ansi/sixel/color.go
- third_party/ansi/sixel/color_test.go
- third_party/ansi/sixel/decoder.go
- third_party/ansi/sixel/encoder.go
- third_party/ansi/sixel/palette.go
- third_party/ansi/sixel/palette_sort.go
- third_party/ansi/sixel/palette_test.go
- third_party/ansi/sixel/raster.go
- third_party/ansi/sixel/raster_test.go
- third_party/ansi/sixel/repeat.go
- third_party/ansi/sixel/repeat_test.go
- third_party/ansi/sixel/sixel_bench_test.go
- third_party/ansi/sixel/sixel_test.go
- third_party/ansi/status.go
- third_party/ansi/style.go
- third_party/ansi/style_test.go
- third_party/ansi/termcap.go
- third_party/ansi/title.go
- third_party/ansi/title_test.go
- third_party/ansi/truncate.go
- third_party/ansi/truncate_test.go
- third_party/ansi/urxvt.go
- third_party/ansi/urxvt_test.go
- third_party/ansi/util.go
- third_party/ansi/wcwidth.go
- third_party/ansi/wcwidth_test.go
- third_party/ansi/width.go
- third_party/ansi/width_test.go
- third_party/ansi/winop.go
- third_party/ansi/wrap.go
- third_party/ansi/wrap_test.go
- third_party/ansi/xterm.go
- third_party/ultraviolet/.gitattributes
- third_party/ultraviolet/.github/actions/libghostty-vt/action.yml
- third_party/ultraviolet/.github/dependabot.yml
- third_party/ultraviolet/.github/workflows/build.yml
- third_party/ultraviolet/.github/workflows/conformance.yml
- third_party/ultraviolet/.github/workflows/coverage.yml
- third_party/ultraviolet/.github/workflows/dependabot-sync.yml
- third_party/ultraviolet/.github/workflows/examples.yml
- third_party/ultraviolet/.github/workflows/lint-sync.yml
- third_party/ultraviolet/.github/workflows/lint.yml
- third_party/ultraviolet/.github/workflows/release.yml
- third_party/ultraviolet/.golangci.yml
- third_party/ultraviolet/.goreleaser.yml
- third_party/ultraviolet/LICENSE
- third_party/ultraviolet/README.md
- third_party/ultraviolet/TUTORIAL.md
- third_party/ultraviolet/border.go
- third_party/ultraviolet/border_test.go
- third_party/ultraviolet/buffer.go
- third_party/ultraviolet/buffer_fill_equivalence_test.go
- third_party/ultraviolet/buffer_test.go
- third_party/ultraviolet/cancelreader_other.go
- third_party/ultraviolet/cancelreader_test.go
- third_party/ultraviolet/cancelreader_windows.go
- third_party/ultraviolet/cell.go
- third_party/ultraviolet/cell_iszero_test.go
- third_party/ultraviolet/cell_test.go
- third_party/ultraviolet/console.go
- third_party/ultraviolet/console_unix.go
- third_party/ultraviolet/console_windows.go
- third_party/ultraviolet/cursor.go
- third_party/ultraviolet/cursor_test.go
- third_party/ultraviolet/decoder.go
- third_party/ultraviolet/decoder_test.go
- third_party/ultraviolet/decoder_utf8_string_test.go
- third_party/ultraviolet/doc.go
- third_party/ultraviolet/environ.go
- third_party/ultraviolet/event.go
- third_party/ultraviolet/event_test.go
- third_party/ultraviolet/go.mod
- third_party/ultraviolet/go.sum
- third_party/ultraviolet/grapheme_width_test.go
- third_party/ultraviolet/internal/casso/casso_test.go
- third_party/ultraviolet/internal/casso/math.go
- third_party/ultraviolet/internal/casso/solver.go
- third_party/ultraviolet/internal/lru/lru.go
- third_party/ultraviolet/internal/lru/lru_test.go
- third_party/ultraviolet/key.go
- third_party/ultraviolet/key_table.go
- third_party/ultraviolet/key_test.go
- third_party/ultraviolet/layout/cache.go
- third_party/ultraviolet/layout/constraint.go
- third_party/ultraviolet/layout/flex.go
- third_party/ultraviolet/layout/layout.go
- third_party/ultraviolet/layout/layout_test.go
- third_party/ultraviolet/layout/padding.go
- third_party/ultraviolet/lineswap_test.go
- third_party/ultraviolet/logger.go
- third_party/ultraviolet/mouse.go
- third_party/ultraviolet/pipeconsole_test.go
- third_party/ultraviolet/poll.go
- third_party/ultraviolet/poll_bsd.go
- third_party/ultraviolet/poll_default.go
- third_party/ultraviolet/poll_default_test.go
- third_party/ultraviolet/poll_fallback.go
- third_party/ultraviolet/poll_fallback_test.go
- third_party/ultraviolet/poll_linux.go
- third_party/ultraviolet/poll_select.go
- third_party/ultraviolet/poll_solaris.go
- third_party/ultraviolet/poll_test.go
- third_party/ultraviolet/poll_windows.go
- third_party/ultraviolet/render_buffer.go
- third_party/ultraviolet/render_buffer_delete_test.go
- third_party/ultraviolet/screen/context.go
- third_party/ultraviolet/screen/screen.go
- third_party/ultraviolet/screen/screen_test.go
- third_party/ultraviolet/styled.go
- third_party/ultraviolet/styled_test.go
- third_party/ultraviolet/tabstop.go
- third_party/ultraviolet/tabstop_test.go
- third_party/ultraviolet/terminal.go
- third_party/ultraviolet/terminal_bsdly.go
- third_party/ultraviolet/terminal_bsdly_other.go
- third_party/ultraviolet/terminal_input_test.go
- third_party/ultraviolet/terminal_other.go
- third_party/ultraviolet/terminal_reader.go
- third_party/ultraviolet/terminal_reader_other.go
- third_party/ultraviolet/terminal_reader_windows.go
- third_party/ultraviolet/terminal_renderer.go
- third_party/ultraviolet/terminal_renderer_hardscroll.go
- third_party/ultraviolet/terminal_renderer_hashmap.go
- third_party/ultraviolet/terminal_renderer_output_test.go
- third_party/ultraviolet/terminal_renderer_test.go
- third_party/ultraviolet/terminal_screen.go
- third_party/ultraviolet/terminal_stop_test.go
- third_party/ultraviolet/terminal_tabdly.go
- third_party/ultraviolet/terminal_tabdly_other.go
- third_party/ultraviolet/terminal_test.go
- third_party/ultraviolet/terminal_unix.go
- third_party/ultraviolet/terminal_windows.go
- third_party/ultraviolet/transformline_bug_test.go
- third_party/ultraviolet/tty.go
- third_party/ultraviolet/tty_other.go
- third_party/ultraviolet/tty_unix.go
- third_party/ultraviolet/tty_windows.go
- third_party/ultraviolet/utils.go
- third_party/ultraviolet/uv.go
- third_party/ultraviolet/widecell_placeholder_test.go
- third_party/ultraviolet/width_test.go
- third_party/ultraviolet/winch.go
- third_party/ultraviolet/winch_other.go
- third_party/ultraviolet/winch_unix.go
- third_party/ultraviolet/window.go
- third_party/vt/LICENSE
- third_party/vt/blank_predicate_equivalence_test.go
- third_party/vt/buffer.go
- third_party/vt/callbacks.go
- third_party/vt/cc.go
- third_party/vt/charset.go
- third_party/vt/csi.go
- third_party/vt/csi_cursor.go
- third_party/vt/csi_mode.go
- third_party/vt/csi_screen.go
- third_party/vt/csi_sgr.go
- third_party/vt/cursor.go
- third_party/vt/cut_short_sequence_test.go
- third_party/vt/damage.go
- third_party/vt/dcs.go
- third_party/vt/emulator.go
- third_party/vt/emulator_test.go
- third_party/vt/esc.go
- third_party/vt/fastprint_content_test.go
- third_party/vt/fastprint_test.go
- third_party/vt/fastprint_touched_test.go
- third_party/vt/flat_buffer.go
- third_party/vt/flat_buffer_test.go
- third_party/vt/flat_cell.go
- third_party/vt/flat_cell_test.go
- third_party/vt/focus.go
- third_party/vt/fuzz_emulator_test.go
- third_party/vt/go.mod
- third_party/vt/go.sum
- third_party/vt/graphics.go
- third_party/vt/handlers.go
- third_party/vt/handlers_cc_test.go
- third_party/vt/handlers_csi.go
- third_party/vt/handlers_csi_status_test.go
- third_party/vt/handoff.go
- third_party/vt/handoff_compact.go
- third_party/vt/handoff_compact_test.go
- third_party/vt/handoff_ring_test.go
- third_party/vt/handoff_test.go
- third_party/vt/hot_mode_flags_test.go
- third_party/vt/image_cursor_bound_test.go
- third_party/vt/key.go
- third_party/vt/keyboard_state.go
- third_party/vt/keyboard_state_test.go
- third_party/vt/keyboard_test.go
- third_party/vt/lazy_alt_screen_contract_test.go
- third_party/vt/lazy_alt_screen_test.go
- third_party/vt/margin_clamp_test.go
- third_party/vt/mode.go
- third_party/vt/mouse.go
- third_party/vt/osc.go
- third_party/vt/osc_test.go
- third_party/vt/pending_sequence_cap_test.go
- third_party/vt/pixel_geometry.go
- third_party/vt/plain_row_predicate_test.go
- third_party/vt/reflow.go
- third_party/vt/reflow_cached.go
- third_party/vt/reflow_cached_test.go
- third_party/vt/reflow_cursor.go
- third_party/vt/reflow_cursor_test.go
- third_party/vt/reflow_history.go
- third_party/vt/reflow_history_test.go
- third_party/vt/reflow_index.go
- third_party/vt/reflow_index_test.go
- third_party/vt/reflow_logical.go
- third_party/vt/reflow_logical_test.go
- third_party/vt/reflow_prepare.go
- third_party/vt/reflow_prepare_test.go
- third_party/vt/reflow_scaling_test.go
- third_party/vt/reflow_shape.go
- third_party/vt/reflow_shape_test.go
- third_party/vt/reflow_stream_reference_test.go
- third_party/vt/reflow_stream_test.go
- third_party/vt/repeat_bound_test.go
- third_party/vt/repeat_multibyte_test.go
- third_party/vt/resize_hidden_test.go
- third_party/vt/runtime_ascii.go
- third_party/vt/runtime_ascii_alias_legacy_test.go
- third_party/vt/runtime_ascii_flat.go
- third_party/vt/runtime_ascii_state.go
- third_party/vt/runtime_ascii_test.go
- third_party/vt/safe_emulator.go
- third_party/vt/screen.go
- third_party/vt/screen_buffer_flat.go
- third_party/vt/screen_buffer_legacy.go
- third_party/vt/screen_copy_contract_test.go
- third_party/vt/screen_scroll_alias_legacy_test.go
- third_party/vt/screen_scroll_blank_template_test.go
- third_party/vt/screen_scroll_callback_test.go
- third_party/vt/screen_scroll_flat.go
- third_party/vt/screen_scroll_mark_test.go
- third_party/vt/screen_scroll_reuse.go
- third_party/vt/screen_scroll_reuse_test.go
- third_party/vt/screen_scroll_rows.go
- third_party/vt/screen_scroll_rows_test.go
- third_party/vt/screen_storage.go
- third_party/vt/screen_storage_bench_test.go
- third_party/vt/screen_storage_safe_test.go
- third_party/vt/screen_test_flat_test.go
- third_party/vt/screen_test_legacy_test.go
- third_party/vt/screen_test_state_test.go
- third_party/vt/scrollback.go
- third_party/vt/scrollback_ascii_flat.go
- third_party/vt/scrollback_ascii_flat_test.go
- third_party/vt/scrollback_bytes.go
- third_party/vt/scrollback_glyph_test.go
- third_party/vt/scrollback_indexed_test.go
- third_party/vt/scrollback_packed.go
- third_party/vt/scrollback_packed_test.go
- third_party/vt/scrollback_plain_pack_test.go
- third_party/vt/scrollback_ring_test.go
- third_party/vt/scrollback_styled.go
- third_party/vt/scrollback_styled_contract_test.go
- third_party/vt/scrollback_test.go
- third_party/vt/terminal.go
- third_party/vt/testdata/fuzz/FuzzEmulatorChunking/0d27553ec3fae3c3
- third_party/vt/testdata/fuzz/FuzzEmulatorChunking/24a49cbde75c0e0a
- third_party/vt/testdata/fuzz/FuzzEmulatorChunking/4efe4407ac537b81
- third_party/vt/utf8.go
- third_party/vt/utf8_run_flat.go
- third_party/vt/utf8_run_legacy.go
- third_party/vt/utf8_test.go
- third_party/vt/vt.go
- third_party/vt/wide_wrap_test.go
- tools/assure/analyzers/coverageaudit/coverageaudit.go
- tools/assure/analyzers/discardaudit/discardaudit.go
- tools/assure/analyzers/discardaudit/discardaudit_test.go
- tools/assure/analyzers/discardaudit/testdata/src/example/example.go
- tools/assure/analyzers/panicaudit/panicaudit.go
- tools/assure/analyzers/panicaudit/panicaudit_test.go
- tools/assure/analyzers/panicaudit/testdata/src/example/example.go
- tools/assure/analyzers/panicaudit/testdata/src/example/example_test.go
- tools/assure/analyzers/unsafeaudit/testdata/src/example/example.go
- tools/assure/analyzers/unsafeaudit/unsafeaudit.go
- tools/assure/analyzers/unsafeaudit/unsafeaudit_test.go
- tools/assure/cmd/ikesu-ledger/assure_delta_workflow_test.go
- tools/assure/cmd/ikesu-ledger/config.go
- tools/assure/cmd/ikesu-ledger/config_test.go
- tools/assure/cmd/ikesu-ledger/delta.go
- tools/assure/cmd/ikesu-ledger/delta_test.go
- tools/assure/cmd/ikesu-ledger/delta_weakening_test.go
- tools/assure/cmd/ikesu-ledger/fixture_test.go
- tools/assure/cmd/ikesu-ledger/gates.go
- tools/assure/cmd/ikesu-ledger/gates_test.go
- tools/assure/cmd/ikesu-ledger/lint.go
- tools/assure/cmd/ikesu-ledger/lint_test.go
- tools/assure/cmd/ikesu-ledger/main.go
- tools/assure/cmd/ikesu-vet/main.go
- tools/assure/go.mod
- tools/assure/go.sum
- tools/assure/internal/audit/comments.go
- tools/assure/internal/coverage/coverage.go
- tools/assure/internal/coverage/coverage_test.go
- tools/assure/internal/ledger/delta.go
- tools/assure/internal/ledger/delta_test.go
- tools/assure/internal/ledger/hashes.go
- tools/assure/internal/ledger/lean.go
- tools/assure/internal/ledger/lean_test.go
- tools/assure/internal/ledger/leanspec.go
- tools/assure/internal/ledger/leanspec_test.go
- tools/assure/internal/ledger/ledger.go
- tools/assure/internal/ledger/ledger_test.go
- tools/assure/internal/ledger/markdown.go
- tools/assure/internal/ledger/markdown_test.go
- tools/assure/internal/ledger/proofs.go
- tools/assure/internal/ledger/scan.go
- tools/assure/internal/ledger/vet.go

</details>

## 例外と監査対象 (182 件)

| 種類 | ファイル | 宣言 | 通番 | 内容 |
| --- | --- | --- | ---: | --- |
| assembly | internal/approver/keychain_darwin.s |  | 0 | b7435f0e31172836c581d7cc2e2d5267f60654036156f4d65ffa71d03c3e2d44 |
| assembly | internal/machinestat/stat_darwin.s |  | 0 | f6816dce8a01b5d4f4e64dc0a16629745ed8cb7cf47c93f463cad7e2d37a37b6 |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 1 | go:cgo_import_dynamic ikesu_approver_SecKeychainFindGenericPassword SecKeychainFindGenericPassword "/System/Library/Frameworks/Security.framework/Versions/A/Security" |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 2 | go:cgo_import_dynamic ikesu_approver_SecKeychainAddGenericPassword SecKeychainAddGenericPassword "/System/Library/Frameworks/Security.framework/Versions/A/Security" |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 3 | go:cgo_import_dynamic ikesu_approver_SecKeychainItemFreeContent SecKeychainItemFreeContent "/System/Library/Frameworks/Security.framework/Versions/A/Security" |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 4 | go:cgo_import_dynamic ikesu_approver_SecKeychainItemDelete SecKeychainItemDelete "/System/Library/Frameworks/Security.framework/Versions/A/Security" |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 5 | go:cgo_import_dynamic ikesu_approver_SecKeychainSetUserInteractionAllowed SecKeychainSetUserInteractionAllowed "/System/Library/Frameworks/Security.framework/Versions/A/Security" |
| cgo-directive | internal/approver/keychain_darwin.go | (package) | 6 | go:cgo_import_dynamic ikesu_approver_CFRelease CFRelease "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation" |
| cgo-directive | internal/machinestat/stat_darwin.go | (package) | 1 | go:cgo_import_dynamic ikesu_machinestat_mach_host_self mach_host_self "/usr/lib/libSystem.B.dylib" |
| cgo-directive | internal/machinestat/stat_darwin.go | (package) | 2 | go:cgo_import_dynamic ikesu_machinestat_host_statistics64 host_statistics64 "/usr/lib/libSystem.B.dylib" |
| golangci-exclusion | .golangci.yml | linters.exclusions.generated | 1 | lax |
| golangci-exclusion | .golangci.yml | linters.exclusions.rules | 1 | linters:<br>    - errcheck<br>path: ^(tests&#124;tools)/ |
| golangci-exclusion | .golangci.yml | linters.exclusions.rules | 2 | linters:<br>    - errcheck<br>path: _test\.go |
| golangci-exclusion | .golangci.yml | linters.exclusions.rules | 3 | linters:<br>    - staticcheck<br>path: _darwin\.go<br>text: 'SA1019: golang.org/x/sys/unix.SYS_' |
| golangci-exclusion | .golangci.yml | linters.exclusions.rules | 4 | linters:<br>    - staticcheck<br>text: 'SA1019: github.com/charmbracelet/x/ansi.TrueColor' |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 1 | (*github.com/coder/websocket.Conn).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 10 | (net.Conn).SetDeadline |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 11 | (net.Conn).SetReadDeadline |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 12 | (net.Conn).SetWriteDeadline |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 13 | (net.Listener).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 14 | fmt.Fprint |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 15 | fmt.Fprintf |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 16 | fmt.Fprintln |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 17 | golang.org/x/sys/unix.Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 18 | golang.org/x/sys/unix.Flock |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 19 | golang.org/x/sys/unix.InotifyRmWatch |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 2 | (*github.com/coder/websocket.Conn).CloseNow |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 20 | golang.org/x/sys/unix.Unlinkat |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 21 | os.Remove |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 22 | os.RemoveAll |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 23 | syscall.Flock |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 24 | syscall.Kill |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 3 | (*net.UnixConn).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 4 | (*net.UnixListener).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 5 | (*os.File).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 6 | (*os.Process).Kill |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 7 | (*os.Process).Signal |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 8 | (io.Closer).Close |
| golangci-exclusion | .golangci.yml | linters.settings.errcheck.exclude-functions | 9 | (net.Conn).Close |
| linkname | internal/approver/keychain_darwin.go | syscall_syscall9 | 1 | go:linkname syscall_syscall9 syscall.syscall9 |
| linkname | internal/machinestat/stat_darwin.go | syscall_syscall6 | 1 | go:linkname syscall_syscall6 syscall.syscall6 |
| nolint | internal/bridge/slack/daemon.go | Daemon.onResolved | 1 | nolint:staticcheck // SA2001: intentional barrier |
| nolint | internal/bridge/slack/daemon.go | Daemon.postUnseenDecision | 1 | nolint:staticcheck // SA2001: intentional barrier |
| nolint | internal/client/oyagoi_store.go | oyagoiStore.load | 1 | nolint:nilnil // A missing file and a saved JSON null both clear the HQ selection. |
| nolint | internal/config/theme_custom.go | ParseThemeColor | 1 | nolint:nilnil // A nil color is the valid terminal-default fill. |
| nolint | internal/guard/assets.go | Assets | 1 | nolint:unused // used by watch_darwin.go |
| nolint | internal/guard/execute.go | authorize | 1 | nolint:staticcheck // SA4009: see above |
| nolint | internal/guard/impact.go | impactCounter.walk | 1 | nolint:nilerr // WalkDir must visit entries returned alongside a ReadDir error. |
| nolint | internal/guard/impact.go | snapshotTarget | 1 | nolint:unconvert // darwin と linux で Dev の型が違う |
| nolint | internal/guard/impact_stat_linux.go | statCtime | 1 | nolint:unconvert // 32ビット環境では型が違う |
| nolint | internal/guard/shell_runtime_test.go | runGuardOptionsScript | 1 | nolint:staticcheck // ST1008: (err, output) order is shared by every caller in this package. |
| nolint | internal/guard/trap_runtime_test.go | runGuardEntry | 1 | nolint:staticcheck // ST1008: (err, output) order is shared by every caller in this package. |
| nolint | internal/server/handoff.go | Server.transferHandoff | 1 | nolint:errcheck // a killed import server exits with an error by design |
| nolint | internal/session/session.go | Load | 1 | nolint:nilnil // The session load contract treats a missing file as a fresh session. |
| nolint | tests/e2e/client_upgrade_test.go | buildStoppedClientUpgradeVersions | 1 | nolint:unused // used by the darwin-only upgrade tests |
| nolint | tests/e2e/isolated_server_test.go | migrationRPC | 1 | nolint:unused // used by rename_ssh_test.go (build tag stage3_ssh) |
| nolint | tests/e2e/isolated_server_test.go | migrationServer | 1 | nolint:unused // used by rename_ssh_test.go (build tag stage3_ssh) |
| nolint | tools/assure/analyzers/coverageaudit/coverageaudit.go | Analyzer | 1 | nolint:nilnil // The analysis driver requires a nil result when ResultType is unset. |
| nolint | tools/assure/analyzers/discardaudit/discardaudit.go | run | 1 | nolint:nilnil // The analysis driver requires a nil result when ResultType is unset. |
| nolint | tools/assure/analyzers/panicaudit/panicaudit.go | run | 1 | nolint:nilnil // The analysis driver requires a nil result when ResultType is unset. |
| nolint | tools/assure/analyzers/unsafeaudit/unsafeaudit.go | run | 1 | nolint:nilnil // The analysis driver requires a nil result when ResultType is unset. |
| panic | cmd/ikesu/bench_stats_pprof.go | init | 1 | panic(err) PANIC: 計測ログを作れなければ、測定値なしで計測を続けず停止する。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 1 | panic("IKESU_HEAP_SERIES_AT must contain increasing positive durations") PANIC: 計測時刻が正の昇順でなければ、指定した順序のスナップショットを保証できない。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 2 | panic(err) PANIC: スナップショットの出力先を作れなければ、計測を停止する。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 3 | panic(err) PANIC: ヒーププロファイルの書き込みに失敗したら、不完全な成果物のまま計測を続けない。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 4 | panic(err) PANIC: プロファイルを閉じる際の失敗も、この測定の出力失敗として扱う。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 5 | panic(err) PANIC: 計測メタデータを符号化できなければ、検証できるスナップショットの組を残せない。 |
| panic | cmd/ikesu/heap_series_pprof.go | init | 6 | panic(err) PANIC: 計測メタデータを保存できなければ、不完全な測定結果を受け入れず停止する。 |
| panic | internal/assure/contract/contract.go | Ensures | 1 | panic("contract: ensures: " + msg) PANIC: 結果が事後条件を破った箇所で停止する。 |
| panic | internal/assure/contract/contract.go | Invariant | 1 | panic("contract: invariant: " + msg) PANIC: 不変条件を破った状態を後続処理に渡さない。 |
| panic | internal/assure/contract/contract.go | Requires | 1 | panic("contract: requires: " + msg) PANIC: 前提違反の呼び出しを、その場で停止してテストで検出する。 |
| panic | internal/benchstage/enabled.go | clock | 1 | panic(err) PANIC: 単調時計を読めなければ、区間を正しく計測できないため計測ビルドを停止する。 |
| panic | internal/benchstage/output.go | Output | 1 | panic(err) PANIC: バイト数とハッシュを符号化できなければ、正しさの検査結果を保存できない。 |
| panic | internal/benchstage/output.go | Output | 2 | panic(err) PANIC: 検査結果ファイルが書けなければ、出力を検証できないため計測ビルドを停止する。 |
| panic | tools/bench/ptyonly/main.go | main | 1 | panic(err) PANIC: PTY を起動できなければ、読み取り速度を測定できないため試験を停止する。 |
| panic | tools/bench/ptyrun/claude_relay.go | runClaudeRelay | 1 | panic(err) PANIC: 中継元の端末寸法が取れなければ同じ環境を再現できない。 |
| panic | tools/bench/ptyrun/claude_relay.go | runClaudeRelay | 2 | panic(err) PANIC: 計測対象の PTY が起動しなければ中継試験を続けられない。 |
| panic | tools/bench/ptyrun/claude_relay.go | runClaudeRelay | 3 | panic(err) PANIC: PTY の寸法が追従しない試験は画面の結果を比較できないため停止する。 |
| panic | tools/bench/ptyrun/drag_trial.go | runDragTrial | 1 | panic(err) PANIC: ドラッグ試験の設定ファイルが読めなければ、指定された試験を実行できない。 |
| panic | tools/bench/ptyrun/drag_trial.go | runDragTrial | 2 | panic(err) PANIC: ドラッグ試験の設定が壊れていれば、有効な試行条件を決められない。 |
| panic | tools/bench/ptyrun/drag_trial.go | runDragTrial | 3 | panic("invalid trial counts/rate") PANIC: 回数・頻度・ウォームアップの指定が不正なら、ドラッグの測定条件を満たさない。 |
| panic | tools/bench/ptyrun/drag_trial.go | runDragTrial | 4 | panic("unsupported drag kind") PANIC: 未対応のドラッグ種別では、操作対象と方向を決められない。 |
| panic | tools/bench/ptyrun/drag_trial.go | runDragTrial | 5 | panic("initial divider not found") PANIC: 初期の境界線が見つからなければ、ドラッグの変化量を測れない。 |
| panic | tools/bench/ptyrun/drag_trial.go | writeMouseInput | 1 | panic(err) PANIC: マウスイベントを書き込めなければ、要求したドラッグ操作を再現できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 1 | panic(fmt.Errorf("invalid terminal image base64: %w", err)) PANIC: 画像文字列が Base64 として壊れていれば、計測用の画像を復元できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 10 | panic("UNSUPPORTED terminal image without explicit ID") PANIC: 画像 ID が無ければ、その後の描画操作を受信画像と対応付けられない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 11 | panic("UNSUPPORTED terminal image action: " + action) PANIC: 未対応の画像操作を含む結果は、画像の表示状態を再現できないため停止する。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 2 | panic("UNSUPPORTED terminal image transport: " + transport) PANIC: 未対応の画像転送方式では、試験対象の画像データを受け取れない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 3 | panic(err) PANIC: ファイル転送の画像が読めなければ、その画像を含む試験結果を検証できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 4 | panic("UNSUPPORTED terminal image compression") PANIC: 未対応の圧縮方式では、画像データを検証できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 5 | panic(err) PANIC: zlib ストリームを開けない場合は、期待される画像データを復元できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 6 | panic(err) PANIC: zlib ストリームを最後まで読めなければ、画像データの完全性を確認できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 7 | panic("invalid terminal image dimensions/length") PANIC: 寸法とデータ長が一致しなければ、試験用画像の画素の範囲を確定できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 8 | panic(err) PANIC: PNG がデコードできない場合は、受信画像を検証できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.accept | 9 | panic(fmt.Sprintf("UNSUPPORTED terminal image format: %d", format)) PANIC: 未対応の画像形式では、受信した画像を検証できない。 |
| panic | tools/bench/ptyrun/kitty_receiver.go | kittyReceiver.place | 1 | panic(fmt.Sprintf("placement of unknown terminal image %d", id)) PANIC: 受信していない画像 ID の配置は、画面上の画像を検証できないため停止する。 |
| panic | tools/bench/ptyrun/main.go | main | 1 | panic(err) PANIC: 子プロセスの識別情報を記録できなければ、測定結果とプロセスを結び付けられない。 |
| panic | tools/bench/ptyrun/main.go | main | 10 | panic(err) PANIC: ペイン別コマンドの JSON が壊れていれば、指定された試験を動かせない。 |
| panic | tools/bench/ptyrun/main.go | main | 11 | panic("more panes than workload commands") PANIC: ワークロードが割り当てられていないペインがあれば、当初の試験条件を満たさない。 |
| panic | tools/bench/ptyrun/main.go | main | 12 | panic("pane command did not reach target") PANIC: 確認マーカーが出なければ、ペインにコマンドが届いたとみなせない。 |
| panic | tools/bench/ptyrun/main.go | main | 13 | panic("missing pane workload") PANIC: 実行先のペインが不足していれば、予定したワークロードを全件動かせない。 |
| panic | tools/bench/ptyrun/main.go | main | 14 | panic("dragtrial needs -timeline") PANIC: ドラッグ試験の応答を測るには、タイムラインを有効にする必要がある。 |
| panic | tools/bench/ptyrun/main.go | main | 15 | panic("invalid dragmeasure") PANIC: ドラッグ計測の寸法と座標が揃わなければ、操作を再現できない。 |
| panic | tools/bench/ptyrun/main.go | main | 16 | panic("mousetimed requires timeline") PANIC: マウスイベントの時刻を照合するには、タイムラインが必要。 |
| panic | tools/bench/ptyrun/main.go | main | 17 | panic("waittoken requires screen observation and timeline") PANIC: 画面のトークンを待つには、画面を観測するタイムラインが必要。 |
| panic | tools/bench/ptyrun/main.go | main | 18 | panic("invalid waittoken") PANIC: 期限またはトークンが無効なら、期待した画面への到達を検査できない。 |
| panic | tools/bench/ptyrun/main.go | main | 2 | panic("status query before image payload completed") PANIC: 画像の受信が途中のまま端末の状態照会に応答すると、試験結果が不完全になる。 |
| panic | tools/bench/ptyrun/main.go | main | 3 | panic(err) PANIC: 計測用の入力を書き込めなければ、予定したワークロードを実行できない。 |
| panic | tools/bench/ptyrun/main.go | main | 4 | panic(err) PANIC: 準備完了を合図するファイルを書けなければ、計測側と実行側を同期できない。 |
| panic | tools/bench/ptyrun/main.go | main | 5 | panic(err) PANIC: 待機条件を構文解析できなければ、指定した件数と期限で試験を行えない。 |
| panic | tools/bench/ptyrun/main.go | main | 6 | panic(err) PANIC: 指定の待機時間を解釈できなければ、測定に必要な期限を設定できない。 |
| panic | tools/bench/ptyrun/main.go | main | 7 | panic("workload markers did not appear") PANIC: 完了マーカーが揃わない場合は対象が処理を終えたとみなせない。 |
| panic | tools/bench/ptyrun/main.go | main | 8 | panic("panecommands needs -timeline") PANIC: ペイン別コマンドの確認には、画面の記録を取るタイムラインが必要。 |
| panic | tools/bench/ptyrun/main.go | main | 9 | panic(err) PANIC: ペイン別コマンドの入力ファイルが読めなければ、試験の入力を確定できない。 |
| panic | tools/bench/ptyrun/monotonic.go | monotonicNS | 1 | panic(err) PANIC: 単調時計を読めないとタイムラインの時刻を比較できない。 |
| panic | tools/bench/ptyrun/timeline.go | newTimeline | 1 | panic(err) PANIC: タイムラインを作れなければ、観測した時刻を評価できない。 |
| panic | tools/bench/ptyrun/timeline.go | newTimeline | 2 | panic("status query before image payload completed") PANIC: 画像受信が完了する前の状態照会は、画面応答の計測条件を満たさない。 |
| panic | tools/bench/ptyrun/timeline.go | timeline.record | 1 | panic(err) PANIC: イベントをタイムラインに保存できなければ、欠けた計測結果を受け入れず停止する。 |
| unsafe-import | internal/approver/keychain_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/guard/ancestor_acl_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/kitty/shm_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/latency/peer_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/machinestat/stat_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/monitor/process_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/platform/open_files_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/platform/platform_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/runtime/legacy_guard_identity_darwin.go | import | 1 | "unsafe" |
| unsafe-import | internal/runtime/read_buffer_drop_batch_test.go | import | 1 | "unsafe" |
| unsafe-import | internal/runtime/reflow_indexed_test.go | import | 1 | "unsafe" |
| unsafe-import | internal/runtime/scrollback_bytes_test.go | import | 1 | "unsafe" |
| unsafe-import | internal/sandbox/sandbox_linux.go | import | 1 | "unsafe" |
| unsafe-import | internal/sandbox/sandbox_linux_test.go | import | 1 | "unsafe" |
| unsafe-import | internal/sandbox/seccomp_linux.go | import | 1 | "unsafe" |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Delete | 1 | unsafe.Pointer SAFETY: 空でない配列の先頭と長さを同期呼び出しへ渡す。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), 0, 0, uintptr(unsafe.Pointer(item)), 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Delete | 2 | unsafe.Pointer SAFETY: 同上。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), 0, 0, uintptr(unsafe.Pointer(item)), 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Delete | 3 | unsafe.Pointer SAFETY: 出力先。鍵束が項目の参照を書く。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), 0, 0, uintptr(unsafe.Pointer(item)), 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 1 | unsafe.Pointer SAFETY: 鍵束が返す C の領域の番地を受ける出力先（Go のヒープの外を指す）。<br>data := new(unsafe.Pointer) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 2 | unsafe.Pointer SAFETY: 空でない配列の先頭と長さを同期呼び出しへ渡す。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(unsafe.Pointer(length)), uintptr(unsafe.Pointer(data)), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 3 | unsafe.Pointer SAFETY: 同上。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(unsafe.Pointer(length)), uintptr(unsafe.Pointer(data)), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 4 | unsafe.Pointer SAFETY: 出力先。鍵束が長さと中身の番地を書く。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(unsafe.Pointer(length)), uintptr(unsafe.Pointer(data)), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 5 | unsafe.Pointer SAFETY: 出力先。鍵束が長さと中身の番地を書く。<br>r1, _, _ := syscall_syscall9(keychainFindAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(unsafe.Pointer(length)), uintptr(unsafe.Pointer(data)), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Load | 6 | unsafe.Slice SAFETY: 鍵束が返した、長さ *length の読み取り専用の領域（SecKeychainItemFreeContent で返すまで有効）を写す。<br>copy(out, unsafe.Slice((*byte)(*data), *length)) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Save | 1 | unsafe.Pointer SAFETY: 空でない配列の先頭と長さを同期呼び出しへ渡す。<br>r1, _, _ := syscall_syscall9(keychainAddAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(len(data)), uintptr(unsafe.Pointer(&amp;data[0])), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Save | 2 | unsafe.Pointer SAFETY: 同上。<br>r1, _, _ := syscall_syscall9(keychainAddAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(len(data)), uintptr(unsafe.Pointer(&amp;data[0])), 0, 0) |
| unsafe-use | internal/approver/keychain_darwin.go | KeychainStore.Save | 3 | unsafe.Pointer SAFETY: 同上。鍵束が中身を写す。<br>r1, _, _ := syscall_syscall9(keychainAddAddr, 0, uintptr(len(svc)), uintptr(unsafe.Pointer(&amp;svc[0])), uintptr(len(acct)), uintptr(unsafe.Pointer(&amp;acct[0])), uintptr(len(data)), uintptr(unsafe.Pointer(&amp;data[0])), 0, 0) |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 1 | unsafe.Pointer SAFETY: GETATTRLIST に NUL 終端のパス、属性指定、書き込み可能な結果領域とその実サイズを渡す。パスは呼出後まで保持する。<br>_, _, errno := syscall.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&amp;attrs)), uintptr(unsafe.Pointer(&amp;result)), unsafe.Sizeof(result), unix.FSOPT_REPORT_FULLSIZE, 0) |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 2 | unsafe.Pointer SAFETY: GETATTRLIST に NUL 終端のパス、属性指定、書き込み可能な結果領域とその実サイズを渡す。パスは呼出後まで保持する。<br>_, _, errno := syscall.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&amp;attrs)), uintptr(unsafe.Pointer(&amp;result)), unsafe.Sizeof(result), unix.FSOPT_REPORT_FULLSIZE, 0) |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 3 | unsafe.Pointer SAFETY: GETATTRLIST に NUL 終端のパス、属性指定、書き込み可能な結果領域とその実サイズを渡す。パスは呼出後まで保持する。<br>_, _, errno := syscall.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&amp;attrs)), uintptr(unsafe.Pointer(&amp;result)), unsafe.Sizeof(result), unix.FSOPT_REPORT_FULLSIZE, 0) |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 4 | unsafe.Sizeof SAFETY: GETATTRLIST に NUL 終端のパス、属性指定、書き込み可能な結果領域とその実サイズを渡す。パスは呼出後まで保持する。<br>_, _, errno := syscall.Syscall6(unix.SYS_GETATTRLIST, uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(&amp;attrs)), uintptr(unsafe.Pointer(&amp;result)), unsafe.Sizeof(result), unix.FSOPT_REPORT_FULLSIZE, 0) |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 5 | unsafe.Sizeof SAFETY: 結果と ACL 参照の長さを実際の Go 構造体のサイズと比較する。Sizeof はメモリを読み出さない。<br>return errno == 0 &amp;&amp; result.Size == uint32(unsafe.Sizeof(result)) &amp;&amp; result.ACL.Offset == int32(unsafe.Sizeof(result.ACL)) &amp;&amp; result.ACL.Length == 0 |
| unsafe-use | internal/guard/ancestor_acl_darwin.go | ancestorHasNoACL | 6 | unsafe.Sizeof SAFETY: 結果と ACL 参照の長さを実際の Go 構造体のサイズと比較する。Sizeof はメモリを読み出さない。<br>return errno == 0 &amp;&amp; result.Size == uint32(unsafe.Sizeof(result)) &amp;&amp; result.ACL.Offset == int32(unsafe.Sizeof(result.ACL)) &amp;&amp; result.ACL.Length == 0 |
| unsafe-use | internal/kitty/shm_darwin.go | shmOpen | 1 | unsafe.Pointer SAFETY: BytePtrFromString で作った NUL 終端名を同期の shm_open に直接渡す。カーネルは呼出後にポインタを保持しない。<br>fd, _, errno := unix.Syscall(unix.SYS_SHM_OPEN, uintptr(unsafe.Pointer(pointer)), uintptr(flags), uintptr(mode)) |
| unsafe-use | internal/kitty/shm_darwin.go | shmUnlink | 1 | unsafe.Pointer SAFETY: BytePtrFromString で作った NUL 終端名を同期の shm_unlink に直接渡す。カーネルは呼出後にポインタを保持しない。<br>_, _, errno := unix.Syscall(unix.SYS_SHM_UNLINK, uintptr(unsafe.Pointer(pointer)), 0, 0) |
| unsafe-use | internal/latency/peer_darwin.go | PeerIdentityOf | 1 | unsafe.Sizeof SAFETY: 固定長の監査トークン配列のバイト数を求める。<br>size := uint32(unsafe.Sizeof(token)) |
| unsafe-use | internal/latency/peer_darwin.go | PeerIdentityOf | 2 | unsafe.Pointer SAFETY: 同期の getsockopt に 32 バイトの出力配列と書き換え可能な長さを渡す。<br>_, _, errno := unix.Syscall6(unix.SYS_GETSOCKOPT, fd, unix.SOL_LOCAL, unix.LOCAL_PEERTOKEN, uintptr(unsafe.Pointer(&amp;token[0])), uintptr(unsafe.Pointer(&amp;size)), 0) |
| unsafe-use | internal/latency/peer_darwin.go | PeerIdentityOf | 3 | unsafe.Pointer SAFETY: 同期の getsockopt に 32 バイトの出力配列と書き換え可能な長さを渡す。<br>_, _, errno := unix.Syscall6(unix.SYS_GETSOCKOPT, fd, unix.SOL_LOCAL, unix.LOCAL_PEERTOKEN, uintptr(unsafe.Pointer(&amp;token[0])), uintptr(unsafe.Pointer(&amp;size)), 0) |
| unsafe-use | internal/latency/peer_darwin.go | PeerIdentityOf | 4 | unsafe.Sizeof SAFETY: 返却されたバイト数を固定長配列の実サイズと比較してから PID と世代を読む。<br>errno != 0 &#124;&#124; size != uint32(unsafe.Sizeof(token)) &#124;&#124; int(token[5]) != pid &#124;&#124; token[7] == 0 |
| unsafe-use | internal/machinestat/stat_darwin.go | hostStatistics | 1 | unsafe.Pointer SAFETY: a non-empty array whose length in 32-bit words is passed as count.<br>status, _, _ := syscall_syscall6(hostStatistics64Addr, hostPort(), flavor, uintptr(unsafe.Pointer(&amp;words[0])), uintptr(unsafe.Pointer(&amp;count)), 0, 0) |
| unsafe-use | internal/machinestat/stat_darwin.go | hostStatistics | 2 | unsafe.Pointer SAFETY: a live uint32 the synchronous call reads and updates.<br>status, _, _ := syscall_syscall6(hostStatistics64Addr, hostPort(), flavor, uintptr(unsafe.Pointer(&amp;words[0])), uintptr(unsafe.Pointer(&amp;count)), 0, 0) |
| unsafe-use | internal/monitor/process_darwin.go | executablePath | 1 | unsafe.Pointer SAFETY: proc_pidpath の同期呼び出しに固定長の出力領域を渡し、カーネルにそのバイト数を渡す。<br>_, _, err := unix.Syscall6(unix.SYS_PROC_INFO, procInfoCallPIDInfo, uintptr(pid), procPIDPathInfo, 0, uintptr(unsafe.Pointer(&amp;path[0])), uintptr(len(path))) |
| unsafe-use | internal/platform/open_files_darwin.go | mappedFiles | 1 | unsafe.Pointer SAFETY: proc_info の同期呼び出しに固定長配列の先頭と、その長さを渡す。<br>n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDInfo, uintptr(pid), regionPathInfo, uintptr(address), uintptr(unsafe.Pointer(&amp;info[0])), infoSize) |
| unsafe-use | internal/platform/open_files_darwin.go | vnodeFDPath | 1 | unsafe.Pointer SAFETY: proc_info の同期呼び出しに固定長配列の先頭と、その長さを渡す。<br>n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDFDInfo, uintptr(pid), vnodePathInfo, uintptr(fd), uintptr(unsafe.Pointer(&amp;info[0])), infoSize) |
| unsafe-use | internal/platform/open_files_darwin.go | vnodeFDs | 1 | unsafe.Pointer SAFETY: proc_info の同期呼び出しに空でない fdInfo 配列の先頭と、その全体のバイト数を渡す。<br>n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, procCallPIDInfo, uintptr(pid), listFDs, 0, uintptr(unsafe.Pointer(&amp;buf[0])), uintptr(len(buf)*fdInfoSize)) |
| unsafe-use | internal/platform/platform_darwin.go | groupPids | 1 | unsafe.Pointer SAFETY: proc_info の同期呼び出しに空でない int32 配列と、要素数を 4 倍したバイト長を渡す。<br>n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, callListPids, typePgrpOnly, uintptr(pgid), 0, uintptr(unsafe.Pointer(&amp;buf[0])), uintptr(len(buf)*4)) |
| unsafe-use | internal/platform/platform_darwin.go | procCwd | 1 | unsafe.Pointer SAFETY: proc_info の同期呼び出しに空でない出力配列の先頭とバイト数を渡す。<br>n, _, errno := unix.Syscall6(unix.SYS_PROC_INFO, callPIDInfo, uintptr(pid), flavorVnodePathInfo, 0, uintptr(unsafe.Pointer(&amp;buf[0])), uintptr(len(buf))) |
| unsafe-use | internal/runtime/legacy_guard_identity_darwin.go | legacyShellStart | 1 | unsafe.Pointer SAFETY: TIOCPTYGNAME の同期 ioctl に固定長の書き込み可能な端末名バッファを渡し、戻った後に NUL 終端を検査する。<br>_, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(unix.TIOCPTYGNAME), uintptr(unsafe.Pointer(&amp;name[0]))) |
| unsafe-use | internal/runtime/read_buffer_drop_batch_test.go | TestShortLineDropBatchMatchesByteWrites | 1 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/read_buffer_drop_batch_test.go | TestShortLineDropBatchMatchesByteWrites | 2 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/reflow_indexed_test.go | TestIndexedHistoryCompactHandoffMetadataStayAligned | 1 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/reflow_indexed_test.go | TestIndexedHistoryCompactHandoffMetadataStayAligned | 2 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/reflow_indexed_test.go | TestIndexedHistoryOutputAndHandoffMetadataStayAligned | 1 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/reflow_indexed_test.go | TestIndexedHistoryOutputAndHandoffMetadataStayAligned | 2 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/scrollback_bytes_test.go | TestByteBoundedScrollbackKeepsLogicalRowsStylesAndResize | 1 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/runtime/scrollback_bytes_test.go | TestByteBoundedScrollbackKeepsLogicalRowsStylesAndResize | 2 | unsafe.Sizeof SAFETY: 行とセルの型が占めるバイト数を求め、テストの容量境界を計算する。<br>rowBytes := int(unsafe.Sizeof(uv.Line{})) + 8*int(unsafe.Sizeof(uv.Cell{})) |
| unsafe-use | internal/sandbox/sandbox_linux.go | Restrict | 1 | unsafe.Sizeof SAFETY: Landlock ABI 3 の属性長は先頭のファイルアクセス項目のバイト数に等しい。<br>size := unsafe.Sizeof(attr.fs) |
| unsafe-use | internal/sandbox/sandbox_linux.go | Restrict | 2 | unsafe.Offsetof SAFETY: Landlock ABI 4 または 5 では scoped より手前の属性だけを渡すため、そのオフセットを長さにする。<br>size = unsafe.Offsetof(attr.scoped) |
| unsafe-use | internal/sandbox/sandbox_linux.go | Restrict | 3 | unsafe.Sizeof SAFETY: Landlock ABI 6 以降には scoped を含む属性構造体の全バイトを渡す。<br>size = unsafe.Sizeof(attr) |
| unsafe-use | internal/sandbox/sandbox_linux.go | Restrict | 4 | unsafe.Pointer SAFETY: 同期の Landlock 呼び出しに属性のアドレスと ABI に合う有効なバイト数を渡す。<br>fd, _, e := unix.Syscall(unix.SYS_LANDLOCK_CREATE_RULESET, uintptr(unsafe.Pointer(&amp;attr)), size, 0) |
| unsafe-use | internal/sandbox/sandbox_linux.go | addPath | 1 | unsafe.Pointer SAFETY: 有効な親 FD を含む x/sys の属性のアドレスを同期呼び出しに渡し、呼出後に FD を閉じる。<br>_, _, e := unix.Syscall6(unix.SYS_LANDLOCK_ADD_RULE, uintptr(ruleset), unix.LANDLOCK_RULE_PATH_BENEATH, uintptr(unsafe.Pointer(&amp;rule)), 0, 0, 0) |
| unsafe-use | internal/sandbox/sandbox_linux.go | addPort | 1 | unsafe.Pointer SAFETY: ネットワーク属性を規則種別に対応する構造体に詰め、同期のカーネル呼び出しに直接渡す。<br>_, _, e := unix.Syscall6(unix.SYS_LANDLOCK_ADD_RULE, ruleset, landlockRuleNetPort, uintptr(unsafe.Pointer(&amp;rule)), 0, 0, 0) |
| unsafe-use | internal/sandbox/sandbox_linux_test.go | boxAction | 1 | unsafe.Pointer SAFETY: 同期 ioctl に、テスト用の 1 バイト入力変数への有効なアドレスを渡す。<br>_, _, e := unix.Syscall(unix.SYS_IOCTL, f.Fd(), unix.TIOCSTI, uintptr(unsafe.Pointer(&amp;c))) |
| unsafe-use | internal/sandbox/seccomp_linux.go | installSeccomp | 1 | unsafe.Pointer SAFETY: SockFprog を同期呼び出しに直接渡す。Filter は構築済みの SockFilter 配列を参照し、Len にその要素数を渡す。<br>_, _, e := unix.Syscall(unix.SYS_SECCOMP, unix.SECCOMP_SET_MODE_FILTER, 0, uintptr(unsafe.Pointer(&amp;prog))) |

## checklocks 注釈 (0 件)

| パッケージ | 型または宣言 | フィールド | 種類 | ロック | ファイル |
| --- | --- | --- | --- | --- | --- |

## パッケージ別の捨てた戻り値と解析診断

- linux/amd64 の解析対象は 61 パッケージ（テスト構成を含む）、1999 ファイル。

- darwin/arm64 の解析対象は 61 パッケージ（テスト構成を含む）、2008 ファイル。

全タグの列は構文走査で見つかった単独代入と変数宣言で呼び出し結果を `_` に捨てた件数です。対象別の破棄は型検査で見つかった複数代入・複数変数宣言の error 結果です。指紋は診断の種類数、診断は重複も含む総件数です。

| パッケージ | 全タグ 単独破棄 | linux/amd64 破棄 | 同 指紋 | 同 診断 | darwin/arm64 破棄 | 同 指紋 | 同 診断 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| github.com/kazuph/ikesu/cmd/ikesu | 3 | 0 | 0 | 0 | 0 | 0 | 0 |
| github.com/kazuph/ikesu/internal/agentview | 0 | 4 | 0 | 0 | 4 | 0 | 0 |
| github.com/kazuph/ikesu/internal/api | 0 | 2 | 1 | 1 | 2 | 1 | 1 |
| github.com/kazuph/ikesu/internal/approver | 1 | 6 | 0 | 0 | 10 | 1 | 5 |
| github.com/kazuph/ikesu/internal/assure/guarded | 0 | 0 | 1 | 1 | 0 | 1 | 1 |
| github.com/kazuph/ikesu/internal/bridge/android | 45 | 60 | 22 | 83 | 60 | 22 | 83 |
| github.com/kazuph/ikesu/internal/bridge/core | 34 | 11 | 2 | 9 | 11 | 2 | 9 |
| github.com/kazuph/ikesu/internal/bridge/macdialog | 15 | 5 | 17 | 28 | 5 | 17 | 28 |
| github.com/kazuph/ikesu/internal/bridge/slack | 36 | 16 | 14 | 26 | 16 | 14 | 26 |
| github.com/kazuph/ikesu/internal/childenv | 2 | 1 | 0 | 0 | 1 | 0 | 0 |
| github.com/kazuph/ikesu/internal/claudeteam | 0 | 2 | 1 | 3 | 2 | 1 | 3 |
| github.com/kazuph/ikesu/internal/cli | 38 | 56 | 8 | 8 | 56 | 8 | 8 |
| github.com/kazuph/ikesu/internal/client | 74 | 43 | 410 | 454 | 44 | 410 | 454 |
| github.com/kazuph/ikesu/internal/config | 0 | 5 | 4 | 5 | 5 | 4 | 5 |
| github.com/kazuph/ikesu/internal/copybuf | 0 | 0 | 1 | 1 | 0 | 1 | 1 |
| github.com/kazuph/ikesu/internal/detect | 1 | 3 | 3 | 3 | 3 | 3 | 3 |
| github.com/kazuph/ikesu/internal/dispatch | 7 | 27 | 7 | 10 | 27 | 7 | 10 |
| github.com/kazuph/ikesu/internal/distribution | 0 | 16 | 2 | 2 | 16 | 2 | 2 |
| github.com/kazuph/ikesu/internal/endpoint | 0 | 0 | 29 | 30 | 0 | 29 | 30 |
| github.com/kazuph/ikesu/internal/filewatch | 0 | 0 | 3 | 4 | 0 | 3 | 4 |
| github.com/kazuph/ikesu/internal/guard | 38 | 183 | 32 | 39 | 183 | 31 | 36 |
| github.com/kazuph/ikesu/internal/herdrimport | 0 | 6 | 0 | 0 | 6 | 0 | 0 |
| github.com/kazuph/ikesu/internal/input | 0 | 0 | 1 | 1 | 0 | 1 | 1 |
| github.com/kazuph/ikesu/internal/kitty | 1 | 2 | 0 | 0 | 2 | 0 | 0 |
| github.com/kazuph/ikesu/internal/latency | 4 | 2 | 3 | 3 | 2 | 3 | 3 |
| github.com/kazuph/ikesu/internal/layout | 1 | 1 | 3 | 3 | 1 | 3 | 3 |
| github.com/kazuph/ikesu/internal/machine | 10 | 2 | 5 | 5 | 2 | 5 | 5 |
| github.com/kazuph/ikesu/internal/machinestat | 0 | 0 | 0 | 0 | 2 | 2 | 3 |
| github.com/kazuph/ikesu/internal/model | 1 | 9 | 13 | 17 | 9 | 13 | 17 |
| github.com/kazuph/ikesu/internal/notify | 0 | 2 | 1 | 1 | 2 | 1 | 1 |
| github.com/kazuph/ikesu/internal/platform | 12 | 2 | 0 | 0 | 2 | 0 | 0 |
| github.com/kazuph/ikesu/internal/plugin | 5 | 5 | 2 | 3 | 5 | 2 | 3 |
| github.com/kazuph/ikesu/internal/render | 4 | 32 | 85 | 119 | 32 | 85 | 119 |
| github.com/kazuph/ikesu/internal/runtime | 38 | 41 | 48 | 80 | 42 | 48 | 80 |
| github.com/kazuph/ikesu/internal/sandbox | 3 | 6 | 0 | 0 | 2 | 0 | 0 |
| github.com/kazuph/ikesu/internal/screenprompt | 0 | 3 | 13 | 25 | 3 | 13 | 25 |
| github.com/kazuph/ikesu/internal/server | 231 | 254 | 97 | 168 | 258 | 97 | 168 |
| github.com/kazuph/ikesu/internal/session | 6 | 14 | 6 | 6 | 14 | 6 | 6 |
| github.com/kazuph/ikesu/internal/sidebarplugin | 1 | 1 | 10 | 14 | 1 | 10 | 14 |
| github.com/kazuph/ikesu/internal/snapshot | 2 | 2 | 2 | 2 | 2 | 2 | 2 |
| github.com/kazuph/ikesu/internal/teststate | 8 | 0 | 2 | 2 | 0 | 2 | 2 |
| github.com/kazuph/ikesu/internal/tui | 171 | 54 | 64 | 126 | 54 | 64 | 126 |
| github.com/kazuph/ikesu/internal/weblink | 1 | 0 | 1 | 1 | 0 | 1 | 1 |
| github.com/kazuph/ikesu/internal/worktree | 0 | 2 | 0 | 0 | 2 | 0 | 0 |
| github.com/kazuph/ikesu/tests/e2e | 61 | 83 | 2 | 2 | 94 | 2 | 2 |
| github.com/kazuph/ikesu/tests/guardmarker | 9 | 12 | 0 | 0 | 12 | 0 | 0 |
| github.com/kazuph/ikesu/tests/parity/tb_file_terminal | 3 | 4 | 0 | 0 | 4 | 0 | 0 |
| github.com/kazuph/ikesu/tests/parity/tb_wire_pixels | 0 | 0 | 1 | 1 | 0 | 1 | 1 |
| github.com/kazuph/ikesu/tests/perf | 4 | 1 | 0 | 0 | 1 | 0 | 0 |
| github.com/kazuph/ikesu/tools/bench/ptyonly | 1 | 1 | 0 | 0 | 1 | 0 | 0 |
| github.com/kazuph/ikesu/tools/bench/ptyrun | 8 | 0 | 0 | 0 | 0 | 0 | 0 |
| 合計 | 879 | 981 | 916 | 1286 | 1000 | 918 | 1291 |

## 有界全数検査 (1 件)

- lean-layout-operations (internal/layout/lean_diff_spec_test.go) Go and Lean agree after each reachable bounded transition。深さ 4、遷移 2846、除外 0、定義域 map[initial:New(1) operations:one concrete input per admissible operation per state]、有効遷移 map[0:178 1:178 10:178 11:178 12:176 13:178 14:178 15:178 2:178 3:178 4:178 5:178 6:178 7:178 8:178 9:178]。

- github.com/kazuph/ikesu/internal/cli（テスト 43 ファイル） `3dc3ef5899804811a30f3d5c20cc53b9447761060163128c66621aca668dbcfc`

- github.com/kazuph/ikesu/internal/layout（テスト 11 ファイル） `89c57e143b30aa24b24aa5a2bb9e9b7c870030c8a2fb521d8ff6e9cde83bd69b`

- github.com/kazuph/ikesu/internal/render（テスト 155 ファイル） `2725fc2a494843c2439326c6bbd85ecee968be4cdc9ed3d05c2b82cb5bd631a7`

- github.com/kazuph/ikesu/internal/tui（テスト 198 ファイル） `f3469a71a0df5aa21f640c247d3dfe2e5c7aa6393cd58eaad816bd199a3c62b4`

## Lean 4 の定理 (15 件)

Lean ソース全体とビルド設定の SHA-256 は `2a046d6cffdb12d87eb332658a67204cfb757a5eed63ab0666ed8bf60e1dce7c`。

Lean 差分テスト専用の有界全数検査は 2846 遷移。

| 定理 | 使用公理 | ツールチェーン | 証明ファイル SHA-256 | 命題 SHA-256 |
| --- | --- | --- | --- | --- |
| IkesuLayout.admissible_step_exists | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | 33ff0c0391a7912d84910bf61dce9738598f46a9a9b8f2d618cc0e6f6aafbafa | 070d44bbdd1305e83560debdb96d343c19da45a7c53a1217a22e1504a6ca9cd1 |
| IkesuLayout.focused_unique | Quot.sound, propext | leanprover/lean4:v4.29.1 | 50430f6303541b7dc64157e7a63de2d688e33cc623b35a9b5479f847ed0ebbaf | 52f359c49808bc4c054cf48b4dd4a440703fc376ad4404610ca33ce5582de5a5 |
| IkesuLayout.new_wf | Quot.sound, propext | leanprover/lean4:v4.29.1 | 0761af9791da420e1cd73771b38c0e288e29312f2ea463188dcdcc8652816376 | 1af457b195261d4bac58facd79687124d59c613fb351da2988f574f934fbc133 |
| IkesuLayout.panes_ids | propext | leanprover/lean4:v4.29.1 | 50430f6303541b7dc64157e7a63de2d688e33cc623b35a9b5479f847ed0ebbaf | a9b9348fdd581443be3701b16ee6524d6e0616b030cd84fe7733bf5336b5bac1 |
| IkesuLayout.panes_inside | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | 50430f6303541b7dc64157e7a63de2d688e33cc623b35a9b5479f847ed0ebbaf | 4d8f7771f4e4776736d6aceb1ee3231f9284052fdafc9a18ab7da58ceea26be9 |
| IkesuLayout.panes_tile | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | 50430f6303541b7dc64157e7a63de2d688e33cc623b35a9b5479f847ed0ebbaf | 1fd7db8a35a250fcba2bcd95ed08cac36c813e034c98a705004f9c922f9c0be4 |
| IkesuLayout.ratio_only_keeps_leaves | propext | leanprover/lean4:v4.29.1 | b795c11c7cd89323ff5f5363f9cc35dbc025227115436278702e00f04d5e6997 | 0d6a25005329662a031163b235967f378cdaf8c6b0b89fad2ed788e23b9185f2 |
| IkesuLayout.restore_wf | Quot.sound, propext | leanprover/lean4:v4.29.1 | 0761af9791da420e1cd73771b38c0e288e29312f2ea463188dcdcc8652816376 | 51f0e316a18f10a14aacd1635d80c5fa3602d98efab26976ccbd154bda33c857 |
| IkesuLayout.rotate_inverse | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | b795c11c7cd89323ff5f5363f9cc35dbc025227115436278702e00f04d5e6997 | c9ff9d440b6cc8058f5dffec72e2bf2281ad23c27b16b7df78fae40808a72fc6 |
| IkesuLayout.rotate_leaves | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | b795c11c7cd89323ff5f5363f9cc35dbc025227115436278702e00f04d5e6997 | 29312834a0bfd131b98364b8d8c7406aa4c686006041e4e0a79dc6c937615dc8 |
| IkesuLayout.run_wf | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | 33ff0c0391a7912d84910bf61dce9738598f46a9a9b8f2d618cc0e6f6aafbafa | 920b39932ee7684445c0958daf6deea2c96e076664748906bce5030e56efeee1 |
| IkesuLayout.step_wf | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | 33ff0c0391a7912d84910bf61dce9738598f46a9a9b8f2d618cc0e6f6aafbafa | 2ce06340daa5735fb9ae32a7eaeb1887229b179f091b0dcb8a4f97baf9852dae |
| IkesuLayout.swap_involution | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | b795c11c7cd89323ff5f5363f9cc35dbc025227115436278702e00f04d5e6997 | 642bafd1c22a6e40feff8f02fcb817afdeb01efd446e878a3b60208077314165 |
| IkesuLayout.tileBool_iff | Classical.choice, Quot.sound, propext | leanprover/lean4:v4.29.1 | f55d078191f5cc61da0a106b292aaca4c994c0350633ed6073ac344d80eb48c9 | e285b41b108f16d135f6aab15b3f911430577a23ccceefbbf1ff194b5bd266b9 |
| IkesuLayout.wfBool_iff | Quot.sound, propext | leanprover/lean4:v4.29.1 | 0761af9791da420e1cd73771b38c0e288e29312f2ea463188dcdcc8652816376 | eda5daf4fc4ad32b38f3a5e7b080ca875b6094dda43cdad4f1073df0c7fddb1b |
