#!/usr/bin/env bash
###############################################################################
# hexstrike-doctor — self-check for the HexStrike-AI image.
#
# Prints build provenance, then probes every tool the server's /health endpoint
# checks by exact command name, classifying each as:
#   OK       present and runs
#   MISSING  not on PATH
#   BROKEN   present but fails to run (missing shared lib / python import error /
#            bad interpreter / wrapper CWD bug)
#
# Exit status: 0 if nothing is MISSING/BROKEN, else 1 — so CI can gate on it.
#
#   docker exec <container> hexstrike-doctor          # human view
#   docker run --rm --entrypoint hexstrike-doctor <image>
###############################################################################
set -u

# Tools whose --version launches something interactive or that read stdin; feed
# them /dev/null AND ignore an EOF-only failure (they are fine in real use).
STDIN_TOOLS=" hash-identifier ophcrack "

TOOLS="
nmap gobuster dirb nikto sqlmap hydra john hashcat
rustscan masscan autorecon nbtscan arp-scan responder nxc enum4linux-ng rpcclient enum4linux
ffuf feroxbuster dirsearch dotdotpwn xsser wfuzz gau waybackurls arjun paramspider x8 jaeles dalfox httpx wafw00f zaproxy katana hakrawler
nuclei wpscan jwt-analyzer
medusa patator hash-identifier ophcrack hashcat-utils
gdb radare2 binwalk ropgadget checksec objdump ghidra pwntools one-gadget ropper angr libc-database pwninit
volatility3 vol steghide foremost exiftool strings xxd file photorec testdisk scalpel bulk-extractor zsteg outguess
prowler scout-suite trivy kube-hunter kube-bench docker-bench-security checkov terrascan
amass subfinder fierce dnsenum theharvester sherlock social-analyzer recon-ng spiderfoot shodan-cli censys-cli
metasploit exploit-db searchsploit
curl httpie anew qsreplace uro
kismet tshark tcpdump
smbmap sleuthkit autopsy evil-winrm airmon-ng airodump-ng aireplay-ng aircrack-ng msfvenom msfconsole
"

is_broken_output() {
  case "$1" in
    *"error while loading shared libraries"*|*"ModuleNotFoundError"*|*"No module named"*|\
    *"Traceback (most recent call last)"*|*"ImportError"*|*"bad interpreter"*|\
    *"cannot execute"*|*": not found"*|*"command not found"*|*"cannot open shared object"*)
      return 0;;
  esac
  return 1
}

# Hard failures only — a genuinely unrunnable binary (missing lib / import / bad
# interpreter). Excludes bare "Traceback"/EOFError, which interactive tools emit
# when they hit EOF on piped stdin despite working fine.
is_hard_broken() {
  case "$1" in
    *"error while loading shared libraries"*|*"ModuleNotFoundError"*|*"No module named"*|\
    *"ImportError"*|*"bad interpreter"*|*"cannot execute"*|\
    *": not found"*|*"command not found"*|*"cannot open shared object"*)
      return 0;;
  esac
  return 1
}

echo "==================== HexStrike Doctor ===================="
if [ -r /etc/hexstrike-build ]; then
  echo "build: $(tr '\n' ' ' < /etc/hexstrike-build)"
fi
echo "---------------------------------------------------------"

ok=0; missing=""; broken=""
for t in $TOOLS; do
  p="$(command -v "$t" 2>/dev/null)"
  if [ -z "$p" ]; then missing="$missing $t"; continue; fi
  out="$(timeout 25 "$t" --version </dev/null 2>&1)"
  if is_broken_output "$out"; then
    # stdin-driven tools raise EOF tracebacks on /dev/null but work for real —
    # re-test by piping a harmless line and accepting any non-crash.
    case "$STDIN_TOOLS" in
      *" $t "*)
        # Re-run feeding a line; accept unless it hard-fails (an EOF traceback
        # after the banner is normal for these interactive tools).
        out2="$(printf '5f4dcc3b5aa765d61d8327deb882cf99\n' | timeout 25 "$t" 2>&1)"
        is_hard_broken "$out2" || { ok=$((ok+1)); continue; } ;;
    esac
    broken="$broken\n  $t ($p) :: $(printf '%s' "$out" | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-160)"
    continue
  fi
  ok=$((ok+1))
done

echo "OK (ran): $ok"
echo
printf 'MISSING (not on PATH):%s\n' "${missing:- none}"
echo
echo -e "BROKEN (present but failed to run):${broken:-\n  none}"
echo "========================================================="

[ -z "$missing" ] && [ -z "$broken" ]
