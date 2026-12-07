#!/bin/bash
set -eo pipefail

cd "$(dirname "$(readlink -f "$0")")/.."

docker compose down
