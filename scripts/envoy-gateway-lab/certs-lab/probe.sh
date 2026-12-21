#!/bin/bash
# probe.sh HOST [PORT]: prints "ok" if a TLS handshake for HOST works, else "FAILED". Helper for waitfor in the steps.
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
tv "$(tlsinfo "$@")" handshake
