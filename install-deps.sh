#!/bin/bash

echo "🚀 Installing BTCYield Platform Dependencies..."

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# Function to check if command succeeded
check_status() {
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}✅ $1 installed successfully${NC}"
    else
        echo -e "${RED}❌ Failed to install $1${NC}"
        return 1
    fi
}

# Clean up previous installations
echo -e "${YELLOW}Cleaning up previous installations...${NC}"
rm -rf node_modules package-lock.json
rm -rf */node_modules */package-lock.json

# Install root dependencies
echo -e "${YELLOW}Installing root dependencies...${NC}"
npm install --legacy-peer-deps
check_status "Root dependencies"

# Install contracts dependencies
echo -e "${YELLOW}Installing smart contract dependencies...${NC}"
cd contracts
npm install
check_status "Contract dependencies"
cd ..

# Install backend dependencies
echo -e "${YELLOW}Installing backend dependencies...${NC}"
cd backend
npm install
check_status "Backend dependencies"
cd ..

# Install frontend dependencies (with force due to peer deps)
echo -e "${YELLOW}Installing frontend dependencies...${NC}"
cd frontend
npm install --force
check_status "Frontend dependencies"
cd ..

echo -e "${GREEN}✅ Installation complete!${NC}"
echo -e "${GREEN}You can now run 'npm run dev' to start the development environment.${NC}"
