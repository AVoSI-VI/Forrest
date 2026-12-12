version     = "1.0.2"
author      = "AVoSI-VI"
description = "Per-file object version control"
license     = "AGPL-3.0-only"
srcDir      = "."
bin         = @["Forrest"]

requires "nim >= 2.2.4"
requires "cligen >= 1.8.9"
requires "jsony >= 1.1.5"
requires "checksums >= 0.2.1"
requires "zippy >= 0.10.16"
requires "mummy >= 0.4.8"
requires "tiny_sqlite >= 0.2.0"
requires "nimcrypto >= 0.6.2"

task buildCli, "Build the CLI-only Forrest binary":
  exec "nim c -d:release --opt:speed --threads:on --hints:off --nimcache:nimcache/cli -o:Forrest Forrest.nim"

task buildWeb, "Build the web-enabled Forrest binary":
  exec "nim c -d:release --opt:speed --hints:off -d:forrestWeb --threads:on --nimcache:nimcache/web -o:Forrest-web Forrest.nim"

task test, "Build both binaries and run the CLI and web test suites":
  exec "nim c -d:release --opt:speed --threads:on --hints:off --nimcache:nimcache/cli -o:Forrest Forrest.nim"
  exec "nim c -d:release --opt:speed --hints:off -d:forrestWeb --threads:on --nimcache:nimcache/web -o:Forrest-web Forrest.nim"
  exec "nim c -r --hints:off tests/test_all.nim"
  exec "nim c -r --hints:off tests/test_storage_config.nim"
  exec "nim c -r --hints:off tests/test_diff_log.nim"
  exec "nim c -r --hints:off tests/test_refs_worktree.nim"
  exec "nim c -r --hints:off tests/test_undo_stash.nim"
  exec "nim c -r --hints:off tests/test_inspect_rewrite_hooks.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_store_contract.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_web_auth_repos.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_web_repo_browser.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_http_sync.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_web_issues_pulls.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_web_admin.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_switches.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_symlinks.nim"
  exec "nim c -r --hints:off tests/test_statcache.nim"
  exec "nim c -r --hints:off --threads:on tests/test_parallel_add.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_merkle_trees.nim"
  exec "nim c -r --hints:off -d:forrestWeb --threads:on tests/test_scale_bench.nim"
  exec "nim c -r --hints:off --threads:on tests/test_delta_commit.nim"
