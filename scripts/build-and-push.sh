#!/bin/bash
# Build and Push Docker Image for CogniZen
# Usage: ./scripts/build-and-push.sh <version>

set -e

# Configuration - CogniZen Standard
PROJECT_NAME="cognizen"
REGISTRY="ghcr.io/cognizen-joe"
VERSION=${1:-"latest"}

# GCP Secret Manager Configuration
GCP_PROJECT_ID="${GCP_PROJECT_ID:-cognizen-467817}"
GITHUB_TOKEN_SECRET="cognizen-github-token"

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Function: Print colored status messages
log_info() { echo -e "${BLUE}ℹ️  $1${NC}"; }
log_success() { echo -e "${GREEN}✅ $1${NC}"; }
log_warning() { echo -e "${YELLOW}⚠️  $1${NC}"; }
log_error() { echo -e "${RED}❌ $1${NC}"; }

# Function: Authenticate with GitHub Container Registry
authenticate_ghcr() {
    log_info "Authenticating with GitHub Container Registry..."
    
    # Retrieve GitHub token from GCP Secret Manager
    local github_token
    if command -v gcloud &> /dev/null; then
        github_token=$(gcloud secrets versions access latest --secret="$GITHUB_TOKEN_SECRET" --project="$GCP_PROJECT_ID" 2>/dev/null)
        if [ $? -eq 0 ] && [ -n "$github_token" ]; then
            echo "$github_token" | docker login ghcr.io -u cognizen-joe --password-stdin
            if [ $? -eq 0 ]; then
                log_success "GitHub Container Registry authentication successful"
                return 0
            else
                log_error "Failed to authenticate with GitHub Container Registry"
                return 1
            fi
        else
            log_error "Failed to retrieve GitHub token from GCP Secret Manager"
            return 1
        fi
    else
        log_error "gcloud CLI not found. Please install and configure gcloud."
        return 1
    fi
}

# Validation
if [ -z "$1" ]; then
    log_error "Version argument required"
    echo "Usage: $0 <version>"
    echo "Example: $0 v1.0.0"
    exit 1
fi

# Authenticate with registry
authenticate_ghcr || exit 1

log_info "Building Docker image for $PROJECT_NAME version $VERSION..."

# Build the image
log_info "Building Docker image..."
docker build -t $REGISTRY/$PROJECT_NAME:$VERSION .
docker tag $REGISTRY/$PROJECT_NAME:$VERSION $REGISTRY/$PROJECT_NAME:latest

log_info "Pushing image to registry..."

# Push to registry
docker push $REGISTRY/$PROJECT_NAME:$VERSION
docker push $REGISTRY/$PROJECT_NAME:latest

log_success "Successfully built and pushed:"
echo "   - $REGISTRY/$PROJECT_NAME:$VERSION"
echo "   - $REGISTRY/$PROJECT_NAME:latest"

echo ""
echo "🚀 Next steps:"
echo "   Deploy to development: docker-compose up -d"
echo "   Deploy to production: ./scripts/deploy.sh production $VERSION"