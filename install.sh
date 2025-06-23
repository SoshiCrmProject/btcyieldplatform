#!/bin/bash

echo "🚀 Installing BTCYield Platform Dependencies..."

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Install root dependencies
echo -e "${YELLOW}Installing root dependencies...${NC}"
npm install --legacy-peer-deps || { echo "Failed to install root dependencies"; exit 1; }

# Install contracts dependencies
echo -e "${YELLOW}Installing smart contract dependencies...${NC}"
cd contracts
npm install --legacy-peer-deps || { echo "Failed to install contract dependencies"; exit 1; }
cd ..

# Install frontend dependencies
echo -e "${YELLOW}Installing frontend dependencies...${NC}"
cd frontend
npm install --legacy-peer-deps || { echo "Failed to install frontend dependencies"; exit 1; }
cd ..

# Install backend dependencies
echo -e "${YELLOW}Installing backend dependencies...${NC}"
cd backend
npm install --legacy-peer-deps || { echo "Failed to install backend dependencies"; exit 1; }
cd ..

echo -e "${GREEN}✅ All dependencies installed successfully!${NC}"
echo -e "${GREEN}You can now run 'npm run dev' to start the development environment.${NC}"
