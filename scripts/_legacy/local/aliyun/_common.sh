#!/usr/bin/env bash
# legacy 转发 stub：旧脚本用 dirname 定位 _common.sh，迁移到 _legacy 后路径断了。
# 真正实现已并入 scripts/_lib/common.sh（2026-12-15 整合）。
# 这里只做转发，保持归档脚本可追溯；不参与常规验证。
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/_lib/common.sh"
