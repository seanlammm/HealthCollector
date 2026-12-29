#!/usr/bin/env python3
"""生成全量 HealthKit 类型清单文档（Markdown）。

数据来源（单一事实源）：
  HealthCollector/Resources/TypeRegistry.json       —— 全量注册表（225 项）
  HealthCollector/Resources/DefaultTypeSelection.json —— 当前默认采集范围（11 项，集合版本 2）

用法：
  python3 scripts/generate_type_inventory.py            # 写入 docs/healthkit-type-inventory.md
  python3 scripts/generate_type_inventory.py --check    # 只校验是否与生成结果一致（不一致退出 1）
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REGISTRY_PATH = ROOT / "HealthCollector/Resources/TypeRegistry.json"
SELECTION_PATH = ROOT / "HealthCollector/Resources/DefaultTypeSelection.json"
OUTPUT_PATH = ROOT / "docs/healthkit-type-inventory.md"

FAMILY_LABELS = {
    "quantity": "数值指标",
    "category": "分类、症状与事件",
    "characteristic": "基本特征",
    "correlation": "组合记录",
    "document": "临床文档",
    "scoredAssessment": "心理量表",
    "clinical": "临床记录（FHIR）",
    "special": "特殊对象",
}
FAMILY_ORDER = [
    "quantity",
    "category",
    "characteristic",
    "correlation",
    "document",
    "scoredAssessment",
    "clinical",
    "special",
]

STATUS_LABELS = {
    "implemented": "已实现",
    "implementedRequiresSpecialAccess": "已实现（需特殊权限）",
    "implementedRequiresChildAuthorization": "已实现（随父对象授权）",
    "implementedRequiresOS26": "已实现（需新系统）",
    "implementedOnDemand": "已实现（按需）",
    "implementedRequiresPerObjectAuthorization": "已实现（逐对象授权）",
    "notImplemented": "未实现",
}


def load_json(path: Path) -> dict:
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def escape_cell(text: object) -> str:
    if text is None:
        return "—"
    value = str(text).strip()
    if not value:
        return "—"
    return value.replace("|", "\\|").replace("\n", " ")


def build_markdown(registry: dict, selection: dict) -> str:
    entries = registry["entries"]
    default_keys = [str(key) for key in selection.get("keys", [])]
    default_set = set(default_keys)
    by_key = {entry["key"]: entry for entry in entries}

    missing = [key for key in default_keys if key not in by_key]
    if missing:
        raise SystemExit("DefaultTypeSelection.json 含注册表中不存在的 key：" + ", ".join(missing))

    lines: list[str] = []
    lines.append("# HealthKit 类型清单（全量注册表与默认采集范围）")
    lines.append("")
    lines.append("> 本文件由脚本生成，不要手工编辑。")
    lines.append("> 生成命令：`python3 scripts/generate_type_inventory.py`")
    lines.append("> 一致性校验：`python3 scripts/generate_type_inventory.py --check`（CI/提交前使用）")
    lines.append("")
    lines.append(f"- 注册表版本：`{escape_cell(registry.get('registryVersion'))}`（SDK {escape_cell(registry.get('sdkVersion'))}）")
    lines.append(f"- 注册表条目：{len(entries)} 项；默认采集范围：{len(default_keys)} 项（集合版本 {selection.get('version', '—')}）")
    lines.append("- 数据来源：`HealthCollector/Resources/TypeRegistry.json`、`HealthCollector/Resources/DefaultTypeSelection.json`")
    lines.append("")
    lines.append(f"## 一、默认采集的 {len(default_keys)} 类")
    lines.append("")
    lines.append(f"当前 iPhone 与 watchOS 默认只申请/采集以下 {len(default_keys)} 类（集合版本 {selection.get('version', '—')}）；其余类型保留历史样本，但默认不新增采集。")
    lines.append("")
    lines.append("| 序号 | 中文名 | key | 家族 |")
    lines.append("| ---: | --- | --- | --- |")
    for index, key in enumerate(default_keys, start=1):
        entry = by_key[key]
        lines.append(
            "| {index} | {name} | `{key}` | {family} |".format(
                index=index,
                name=escape_cell(entry.get("chineseName")),
                key=escape_cell(entry["key"]),
                family=escape_cell(FAMILY_LABELS.get(entry.get("family"), entry.get("family"))),
            )
        )
    lines.append("")
    lines.append("## 二、如何调整读取类别")
    lines.append("")
    lines.append("1. **App 内逐项调整（最快，立即生效）**：类型目录 → 选中类型 → 打开/关闭“启用”。只有已启用的类型会进入下一次授权请求、observer 注册与采集；关闭不会删除已采集的历史样本。")
    lines.append("2. **调整默认集合（影响新安装与旧库升级）**：修改 `HealthCollector/Resources/DefaultTypeSelection.json` 的 `keys`，并把 `version` 加 1；重跑本脚本更新文档；重新构建。旧库启动时检测到版本提升会按 `CollectionCoordinator` 的迁移规则升级：v1→v2 只补开新增的 HRV RMSSD 并保留此前手动启停；新库或更早旧库按当前集合重设一次，之后仍尊重用户手动启停。")
    lines.append("3. **临时放开普通组（慎用）**：总览/类型目录/设置里的“启用普通组”需要二次确认，会启用全部普通类型（约 200 项），下一次“请求读取权限”会向系统申请这些类型的读取授权。临床、凭证、附件仍需单独启用。")
    lines.append("")
    lines.append("说明：")
    lines.append("")
    lines.append("- 本清单是注册表全量，不代表都会采集；“默认启用”列只标出当前默认集合。")
    lines.append("- `watchOS 禁止` 为“是”的类型不会在手表端申请（手表端只申请手表可用子集）。")
    lines.append("- 导出包 `samples/` 只包含实际采集到的类型；`type_catalog.json` 仍登记完整注册表。")
    lines.append("")
    lines.append("## 三、全量类型清单（按家族分组）")
    lines.append("")
    for family in FAMILY_ORDER:
        group_entries = [entry for entry in entries if entry.get("family") == family]
        if not group_entries:
            continue
        group_entries.sort(key=lambda entry: (str(entry.get("chineseName", "")), str(entry.get("key", ""))))
        lines.append(f"### {FAMILY_LABELS.get(family, family)}（{len(group_entries)} 项）")
        lines.append("")
        lines.append("| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |")
        lines.append("| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |")
        for index, entry in enumerate(group_entries, start=1):
            is_default = entry["key"] in default_set
            lines.append(
                "| {index} | {name} | `{key}` | `{identifier}` | {group} | {ios} | {watchos} | {prohibited} | {status} | {default} |".format(
                    index=index,
                    name=escape_cell(entry.get("chineseName")),
                    key=escape_cell(entry["key"]),
                    identifier=escape_cell(entry.get("identifier")),
                    group=escape_cell(entry.get("group")),
                    ios=escape_cell(entry.get("iosMin")),
                    watchos=escape_cell(entry.get("watchosMin")),
                    prohibited="是" if entry.get("watchosProhibited") else "否",
                    status=escape_cell(STATUS_LABELS.get(entry.get("implementationStatus"), entry.get("implementationStatus"))),
                    default="✓" if is_default else "",
                )
            )
        lines.append("")

    lines.append("## 四、家族汇总")
    lines.append("")
    lines.append("| 家族 | 条目数 | 默认启用 |")
    lines.append("| --- | ---: | ---: |")
    for family in FAMILY_ORDER:
        group_entries = [entry for entry in entries if entry.get("family") == family]
        if not group_entries:
            continue
        default_count = sum(1 for entry in group_entries if entry["key"] in default_set)
        lines.append(f"| {FAMILY_LABELS.get(family, family)} | {len(group_entries)} | {default_count} |")
    lines.append(f"| **合计** | **{len(entries)}** | **{len(default_keys)}** |")
    lines.append("")

    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="生成 HealthKit 全量类型清单 Markdown")
    parser.add_argument("--check", action="store_true", help="只校验文档是否与生成结果一致")
    args = parser.parse_args()

    registry = load_json(REGISTRY_PATH)
    selection = load_json(SELECTION_PATH)
    content = build_markdown(registry, selection)

    if args.check:
        current = OUTPUT_PATH.read_text(encoding="utf-8") if OUTPUT_PATH.exists() else ""
        if current != content:
            print(f"清单文档已过期：{OUTPUT_PATH.relative_to(ROOT)}", file=sys.stderr)
            print("请运行：python3 scripts/generate_type_inventory.py", file=sys.stderr)
            return 1
        print(f"清单文档一致：{OUTPUT_PATH.relative_to(ROOT)}")
        return 0

    OUTPUT_PATH.write_text(content, encoding="utf-8")
    print(f"已写入 {OUTPUT_PATH.relative_to(ROOT)}（{len(content.splitlines())} 行）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
