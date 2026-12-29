#!/bin/bash
ADMIN_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ADMIN_DIR/.."
python3 "$ADMIN_DIR/tools/publish_pack.py" "$@"
echo ""
read -n1 -r -p "キーを押して閉じます..."
