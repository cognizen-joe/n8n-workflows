#!/bin/bash
# Deploy CogniZen LibreChat to production
# Usage: ./scripts/deploy.sh production <version>

set -e

# Configuration - LibreChat Compatible
PROJECT_NAME="cognizen"
REGISTRY="ghcr.io/cognizen-joe"
ENVIRONMENT=${1:-""}
VERSION=${2:-""}

if [ -z "$ENVIRONMENT" ] || [ -z "$VERSION" ]; then
    echo "❌ Environment and version arguments required"
    echo "Usage: $0 production <version>"
    echo "Example: $0 production v1.0.0"
    exit 1
fi

if [ "$ENVIRONMENT" != "production" ]; then
    echo "❌ Environment must be 'production'"
    echo "Note: For local development, use 'docker-compose up' instead"
    exit 1
fi

echo "🚀 Deploying $PROJECT_NAME version $VERSION to $ENVIRONMENT..."

# Set production variables - LibreChat Compatible
DOMAIN="cognizen.dev"
COMPOSE_FILE="deploy-compose.yml"

# Check if image exists
if ! docker pull $REGISTRY/$PROJECT_NAME:$VERSION > /dev/null 2>&1; then
    echo "❌ Image $REGISTRY/$PROJECT_NAME:$VERSION not found in registry"
    echo "   Build the image first: ./scripts/build-and-push.sh $VERSION"
    exit 1
fi

echo "✅ Image found in registry"

# Create pre-deployment backup
echo "📦 Creating pre-deployment backup..."
BACKUP_DIR="deployment-backups"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_NAME="$BACKUP_DIR/pre-deploy-$VERSION-$TIMESTAMP"

mkdir -p "$BACKUP_DIR"

# Backup current deployment state
if [ -f "$COMPOSE_FILE" ]; then
    cp "$COMPOSE_FILE" "$BACKUP_NAME.deploy-compose.yml"
    echo "✅ Backed up deployment config"
fi

if [ -f ".env" ]; then
    cp ".env" "$BACKUP_NAME.env"
    echo "✅ Backed up environment config"
fi

# Create rollback script
cat > "$BACKUP_NAME.rollback.sh" << 'ROLLBACK_EOF'
#!/bin/bash
# Auto-generated rollback script
BACKUP_NAME=$(basename "$0" .rollback.sh)
echo "🔄 Rolling back deployment..."
if [ -f "${BACKUP_NAME}.deploy-compose.yml" ]; then
    cp "${BACKUP_NAME}.deploy-compose.yml" deploy-compose.yml
    echo "✅ Restored deployment config"
fi
if [ -f "${BACKUP_NAME}.env" ]; then
    cp "${BACKUP_NAME}.env" .env
    echo "✅ Restored environment config"
fi
docker-compose -f deploy-compose.yml down
docker-compose -f deploy-compose.yml up -d
echo "✅ Rollback complete"
ROLLBACK_EOF

chmod +x "$BACKUP_NAME.rollback.sh"
echo "✅ Created rollback script: $BACKUP_NAME.rollback.sh"

# Create deployment compose file if it doesn't exist
if [ ! -f "$COMPOSE_FILE" ]; then
    echo "📝 Creating $COMPOSE_FILE..."
    cat > "$COMPOSE_FILE" << EOF
version: '3.8'
services:
  app:
    image: $REGISTRY/$PROJECT_NAME:$VERSION
    ports:
      - "80:3080"
    environment:
      - NODE_ENV=production
    env_file:
      - .env
    restart: unless-stopped
    depends_on:
      - mongodb
      - redis
    deploy:
      resources:
        limits:
          memory: 1G
          cpus: '0.5'

  mongodb:
    image: mongo:7.0
    volumes:
      - mongodb_data:/data/db
    restart: unless-stopped
    deploy:
      resources:
        limits:
          memory: 512M

  redis:
    image: redis:7-alpine
    volumes:
      - redis_data:/data
    restart: unless-stopped
    deploy:
      resources:
        limits:
          memory: 256M

volumes:
  mongodb_data:
  redis_data:
EOF
fi

echo "📋 Deploying with $COMPOSE_FILE..."

# Regenerate the deploy-compose.yml from template
echo "🔄 Regenerating $COMPOSE_FILE from template..."
if [ -f "scripts/generate-compose-stdlib.py" ]; then
    python3 scripts/generate-compose-stdlib.py production
    if [ $? -ne 0 ]; then
        echo "❌ Failed to generate $COMPOSE_FILE"
        exit 1
    fi
    echo "✅ Successfully generated $COMPOSE_FILE"
else
    echo "⚠️  Template generator not found, using existing $COMPOSE_FILE"
fi

# Deploy using image-based method (production-ready)
echo "🚀 Using image-based deployment (${COMPOSE_FILE})..."
docker-compose -f "$COMPOSE_FILE" down
docker-compose -f "$COMPOSE_FILE" pull  
docker-compose -f "$COMPOSE_FILE" up -d

echo ""
echo "🎯 CogniZen Platform Deployment:"
echo "   📦 Image-based deployment complete"
echo "   🏗️  Droplets as container hosts architecture"
echo "   🔄 Same process across all environments"

echo "⏳ Waiting for services to start..."
sleep 10

# Health check
echo "🏥 Checking health..."
if curl -f "http://localhost/health" > /dev/null 2>&1; then
    echo "✅ Deployment successful!"
    echo "🌐 Access your application at: https://$DOMAIN"
    echo "🏥 Health check: https://$DOMAIN/health"
else
    echo "❌ Health check failed"
    echo "📋 Checking logs..."
    docker-compose -f "$COMPOSE_FILE" logs --tail=50
    exit 1
fi

echo ""
echo "📊 Deployment Summary:"
echo "   Environment: $ENVIRONMENT"
echo "   Version: $VERSION"
echo "   Domain: $DOMAIN"
echo "   Image: $REGISTRY/$PROJECT_NAME:$VERSION"
echo ""
echo "🛡️ Backup & Recovery:"
echo "   Pre-deploy backup: $BACKUP_NAME.*"
echo "   Rollback script: $BACKUP_NAME.rollback.sh"
echo "   Usage: ./$BACKUP_NAME.rollback.sh"
echo ""
echo "✅ Deployment completed successfully with automatic backup protection!" 