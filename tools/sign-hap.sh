#!/bin/bash
# ---------------------------------------------------------------------------
# motty-ohos · 给 HAP 签名（本地侧载用的 debug 证书）
#
#   bash tools/sign-hap.sh <in.hap> <out.hap>
#
# 依赖：
#   - hap-sign-tool.jar（通常来自 SDK/toolchains 或 devecocli；用 HAP_SIGN_JAR 指定）
#   - 签名材料：hap/build-profile.json5 里 signingConfigs.default 指向的
#     .cer / .p7b / .p12（从 build-profile.example.json5 复制后填写，不入库）
#
# 说明：签名流程与同类第三方鸿蒙移植项目一致（devecocli 登录后也可用它一路生成
#       profile）。本脚本只做「用已有材料签一个 HAP」，不负责申请证书。
# ---------------------------------------------------------------------------
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

IN="$1"
OUT="$2"
[ -n "$IN" ] && [ -n "$OUT" ] || { echo "用法: bash tools/sign-hap.sh <in.hap> <out.hap>"; exit 2; }
[ -f "$IN" ] || { echo "找不到 $IN"; exit 1; }

JAR="${HAP_SIGN_JAR:-$ROOT/.cache/hap-sign-tool.jar}"
[ -f "$JAR" ] || { echo "缺少 $JAR（用 HAP_SIGN_JAR 指定）"; exit 1; }

PROFILE="$ROOT/hap/build-profile.json5"
[ -f "$PROFILE" ] || { echo "缺少 $PROFILE（先 cp build-profile.example.json5 build-profile.json5）"; exit 1; }

JAVA="${MOTTY_SIGN_JAVA:-$(command -v java 2>/dev/null || echo /data/service/hnp/bin/java)}"
JOPTS="${MOTTY_SIGN_JAVA_OPTS:--Xshare:off -XX:-UsePerfData -XX:+UseSerialGC -Xmx96m}"

# 从 build-profile.json5 读取 default signingConfig 的材料（去注释后按 JSON 解析）
read -r CERT KEYALIAS PROFILEFILE STORE STOREPW KEYPW <<EOF
$(python3 - "$PROFILE" <<'PY'
import json, re, sys
s = re.sub(r"//[^\n]*", "", open(sys.argv[1], encoding="utf-8").read())
cfg = json.loads(s)
m = next(c["material"] for c in cfg["app"]["signingConfigs"] if c["name"] == "default")
print(m["certpath"], m.get("keyAlias", "debugKey"), m["profile"], m["storeFile"], m["storePassword"], m["keyPassword"])
PY
)
EOF

[ -f "$CERT" ] || { echo "找不到证书 $CERT"; exit 1; }
[ -f "$PROFILEFILE" ] || { echo "找不到 profile $PROFILEFILE"; exit 1; }
[ -f "$STORE" ] || { echo "找不到 keystore $STORE"; exit 1; }

# 密码可能是加密串：与 devecocli 生成的一致时需先解密。这里约定：
#   - 若 storePassword 以明文给出：直接用；
#   - 若为 devecocli 加密串：用 HAP_SIGN_DECIPHER 脚本解密（可选，见 README）。
if [ -n "${HAP_SIGN_DECIPHER:-}" ] && [ -x "${HAP_SIGN_DECIPHER}" ]; then
  STOREPW=$("$HAP_SIGN_DECIPHER" "$STOREPW")
  KEYPW=$("$HAP_SIGN_DECIPHER" "$KEYPW")
fi

mkdir -p "$(dirname "$ROOT/.tmp/sign.log")"
rm -f "$OUT" 2>/dev/null || true
echo "== 签名 $IN -> $OUT =="
# shellcheck disable=SC2086
"$JAVA" $JOPTS -jar "$JAR" sign-app -mode localSign \
  -signCode 1 -compatibleVersion 12 -signAlg SHA256withECDSA \
  -keyAlias "$KEYALIAS" -keyPwd "$KEYPW" \
  -appCertFile "$CERT" -profileFile "$PROFILEFILE" \
  -inFile "$IN" -outFile "$OUT" \
  -keystoreFile "$STORE" -keystorePwd "$STOREPW" \
  > "$ROOT/.tmp/sign.log" 2>&1 || { echo "签名失败"; tail -12 "$ROOT/.tmp/sign.log"; exit 1; }
grep -E "Sign Hap success|sign-app success" "$ROOT/.tmp/sign.log" | tail -1 | sed 's/^/   /' || true
ls -l "$OUT"
