#!/bin/bash

# Exit on error
set -eo pipefail

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"

# Colors for output
BLUE='\033[0;34m'
GREEN='\033[0;32m'
NC='\033[0m' # No Color

echo -e "${BLUE}🔄 Restarting application...${NC}"

# Stop the application
"$SCRIPT_DIR/stop.sh"

# Start the application
"$SCRIPT_DIR/deploy.sh"

echo -e "${GREEN}✅ Application restarted successfully${NC}" 
