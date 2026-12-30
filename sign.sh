#!/usr/bin/env bash
# ldid 伪签名（巨魔/越狱通用）
set -e
BIN="$1"
TC=/opt/linux-ios-arm64e-toolchain
LDID="$TC/toolchain/linux/iphone/bin/ldid"
if [ -z "$BIN" ] || [ ! -f "$BIN" ]; then
  echo "sign.sh: 二进制不存在: $BIN"; exit 1
fi
"$LDID" -S "$BIN"
echo "==> 已 ldid 伪签名: $(basename "$BIN")"
