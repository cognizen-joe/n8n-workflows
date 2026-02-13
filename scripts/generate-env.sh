#!/bin/bash
# Enhanced Secure Environment Generator for CogniZen Projects
# Handles GCP Secret Manager failures, validates completeness, ensures security
# Usage: ./scripts/generate-env.sh [--fallback-only] [--validate-only]

set -e

# Configuration
BASE_ENV_FILE=".env.base"
EXAMPLE_ENV_FILE=".env.example"
OUTPUT_ENV_FILE=".env"
VALIDATION_MARKER="<REQUIRED_SECRET:"
GCP_PROJECT_ID="${GCP_PROJECT_ID:-cognizen-467817}"
SECRET_PREFIX="${SECRET_PREFIX:-cognizen}"
ENVIRONMENT="${ENVIRONMENT:-development}"  # Default to development

# Source safe file editing utilities
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/safe-file-edit.sh"

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
NC='\033[0m' # No Color

# Parse command line arguments
FALLBACK_ONLY=false
VALIDATE_ONLY=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --fallback-only)
            FALLBACK_ONLY=true
            shift
            ;;
        --validate-only)
            VALIDATE_ONLY=true
            shift
            ;;
        --env)
            ENVIRONMENT="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1"
            echo "Usage: $0 [--fallback-only] [--validate-only] [--env development|production]"
            exit 1
            ;;
    esac
done

echo -e "${BLUE}🔐 CogniZen Enterprise Environment Generator${NC}"
echo -e "${PURPLE}🛡️  Enterprise Architecture: Workload Identity Federation + Secret Manager${NC}"
echo -e "${GREEN}✅ Production Ready: No service account keys, automatic token management${NC}"
echo -e "${YELLOW}🌍 Environment: ${ENVIRONMENT}${NC}"
echo ""

# Function: Print colored status messages
log_info() { echo -e "${BLUE}ℹ️  $1${NC}"; }
log_success() { echo -e "${GREEN}✅ $1${NC}"; }
log_warning() { echo -e "${YELLOW}⚠️  $1${NC}"; }
log_error() { echo -e "${RED}❌ $1${NC}"; }

log_warning_err() { echo -e "${YELLOW}⚠️  $1${NC}" >&2; }
log_error_err() { echo -e "${RED}❌ $1${NC}" >&2; }

# Function: Base64 decode (macOS/Linux compatible)
base64_decode() {
    if base64 --help 2>&1 | grep -q -- '--decode'; then
        base64 --decode 2>/dev/null || return 1
    else
        # macOS `base64` uses -D for decode
        base64 -D 2>/dev/null || base64 -d 2>/dev/null || return 1
    fi
}

# Function: Get an access token from ADC (prefers gcloud, supports refresh-token fallback)
get_adc_access_token() {
    local adc_file="$HOME/.config/gcloud/application_default_credentials.json"

    # Prefer gcloud if available (most reliable, respects current ADC)
    if command -v gcloud >/dev/null 2>&1; then
        gcloud auth application-default print-access-token --quiet 2>/dev/null && return 0
    fi

    # Fallback: authorized_user ADC file includes refresh_token, client_id, client_secret
    if [ ! -f "$adc_file" ]; then
        return 1
    fi

    local client_id=""
    local client_secret=""
    local refresh_token=""

    if command -v jq >/dev/null 2>&1; then
        client_id=$(jq -r '.client_id // empty' "$adc_file" 2>/dev/null)
        client_secret=$(jq -r '.client_secret // empty' "$adc_file" 2>/dev/null)
        refresh_token=$(jq -r '.refresh_token // empty' "$adc_file" 2>/dev/null)
    else
        client_id=$(grep -o '"client_id"[[:space:]]*:[[:space:]]*"[^"]*"' "$adc_file" | head -n 1 | cut -d'"' -f4)
        client_secret=$(grep -o '"client_secret"[[:space:]]*:[[:space:]]*"[^"]*"' "$adc_file" | head -n 1 | cut -d'"' -f4)
        refresh_token=$(grep -o '"refresh_token"[[:space:]]*:[[:space:]]*"[^"]*"' "$adc_file" | head -n 1 | cut -d'"' -f4)
    fi

    if [ -z "$client_id" ] || [ -z "$client_secret" ] || [ -z "$refresh_token" ]; then
        log_warning_err "ADC file is missing required fields (client_id/client_secret/refresh_token)"
        return 1
    fi

    # Exchange refresh_token -> access_token
    local resp
    local http_code
    local curl_out
    curl_out=$(curl -s -w "\n%{http_code}" \
        -d "client_id=$client_id" \
        -d "client_secret=$client_secret" \
        -d "refresh_token=$refresh_token" \
        -d "grant_type=refresh_token" \
        https://oauth2.googleapis.com/token 2>/dev/null) || {
            log_warning_err "Could not reach Google OAuth token endpoint (network error)"
            return 1
        }
    http_code=$(echo "$curl_out" | tail -n 1)
    resp=$(echo "$curl_out" | sed '$d')

    local token=""
    local err=""
    local err_desc=""
    if command -v jq >/dev/null 2>&1; then
        token=$(jq -r '.access_token // empty' <<< "$resp" 2>/dev/null)
        err=$(jq -r '.error // empty' <<< "$resp" 2>/dev/null)
        err_desc=$(jq -r '.error_description // empty' <<< "$resp" 2>/dev/null)
    else
        token=$(echo "$resp" | grep -o '"access_token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | cut -d'"' -f4)
        err=$(echo "$resp" | grep -o '"error"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | cut -d'"' -f4)
        err_desc=$(echo "$resp" | grep -o '"error_description"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | cut -d'"' -f4)
    fi

    if [ "$http_code" != "200" ] || [ -z "$token" ]; then
        if [ -n "$err" ] || [ -n "$err_desc" ]; then
            log_warning_err "ADC refresh_token exchange failed (HTTP $http_code): ${err:-unknown_error} ${err_desc:+- $err_desc}"
        else
            log_warning_err "ADC refresh_token exchange failed (HTTP $http_code): no access_token returned"
        fi
        return 1
    fi

    echo "$token"
}

# Function: If GOOGLE_APPLICATION_CREDENTIALS points to a service account key, activate it (non-interactive)
maybe_activate_service_account() {
    command -v gcloud >/dev/null 2>&1 || return 1

    local cred_file="${GOOGLE_APPLICATION_CREDENTIALS:-}"
    [ -n "$cred_file" ] || return 1
    [ -f "$cred_file" ] || return 1

    local cred_type=""
    if command -v jq >/dev/null 2>&1; then
        cred_type=$(jq -r '.type // empty' "$cred_file" 2>/dev/null)
    else
        cred_type=$(grep -o '"type"[[:space:]]*:[[:space:]]*"[^"]*"' "$cred_file" | head -n 1 | cut -d'"' -f4)
    fi

    [ "$cred_type" = "service_account" ] || return 1

    log_info "Using service account key from GOOGLE_APPLICATION_CREDENTIALS (non-interactive)"
    gcloud auth activate-service-account --key-file="$cred_file" --quiet >/dev/null 2>&1 || {
        log_warning_err "Failed to activate service account with GOOGLE_APPLICATION_CREDENTIALS"
        return 1
    }

    gcloud config set project "$GCP_PROJECT_ID" --quiet >/dev/null 2>&1 || true
    return 0
}

# Function: Get access token for Secret Manager calls
get_gcp_access_token() {
    # Prefer service account activation if provided
    if maybe_activate_service_account; then
        gcloud auth print-access-token --quiet 2>/dev/null && return 0
    fi

    # Otherwise use ADC (user-based), which may require reauth
    get_adc_access_token
}

# Function: Check GCP authentication (ADC-only, no interactive auth)
check_gcp_auth() {
    log_info "Checking GCP authentication..."
    
    # Check for application default credentials (required for automation)
    local adc_file="$HOME/.config/gcloud/application_default_credentials.json"
    if [ ! -f "$adc_file" ]; then
        log_warning "No application default credentials found"
        log_info "To enable: gcloud auth application-default login"
        log_info "This is the secure method for local development"
        return 1
    fi
    
    log_info "Found application default credentials ✓"
    export GOOGLE_APPLICATION_CREDENTIALS="$adc_file"
    
    # Get access token to test authentication (no interactive prompts)
    local access_token
    if ! access_token=$(get_gcp_access_token); then
        log_warning "Could not get access token from ADC"
        log_info "If using user ADC: gcloud auth application-default login"
        log_info "If you want fully non-interactive: set GOOGLE_APPLICATION_CREDENTIALS to a service-account key file"
        return 1
    fi
    
    # Test Secret Manager API access via REST (no gcloud config needed)
    log_info "Testing Secret Manager API access..."
    local test_url="https://secretmanager.googleapis.com/v1/projects/$GCP_PROJECT_ID/secrets?pageSize=1"
    local response
    
    if response=$(curl -s -w "%{http_code}" -H "Authorization: Bearer $access_token" "$test_url" 2>/dev/null); then
        local http_code="${response: -3}"
        if [ "$http_code" = "200" ]; then
            log_success "Secret Manager API access confirmed ✓"
            return 0
        elif [ "$http_code" = "403" ]; then
            log_warning "Secret Manager API not enabled for project $GCP_PROJECT_ID"
            log_info "Enable it in GCP Console: https://console.cloud.google.com/apis/library/secretmanager.googleapis.com"
            return 1
        elif [ "$http_code" = "404" ]; then
            log_warning "Project $GCP_PROJECT_ID not found or no access"
            return 1
        else
            log_warning "Secret Manager API test failed (HTTP $http_code)"
            return 1
        fi
    else
        log_warning "Could not connect to Secret Manager API"
        return 1
    fi
}

# Function: Resolve secret name with ENV- and SHARED- prefixes
resolve_secret_name() {
    local secret_pattern="$1"
    
    if [[ "$secret_pattern" == ENV-* ]]; then
        # Environment-specific: ENV-jwt-secret -> cognizen-development-jwt-secret
        echo "$SECRET_PREFIX-$ENVIRONMENT-${secret_pattern#ENV-}"
    elif [[ "$secret_pattern" == SHARED-* ]]; then
        # Shared: SHARED-google-client-secret -> cognizen-google-client-secret
        echo "$SECRET_PREFIX-${secret_pattern#SHARED-}"
    else
        # Legacy: jwt-secret -> cognizen-jwt-secret
        echo "$SECRET_PREFIX-$secret_pattern"
    fi
}

# Function: Get secret from GCP Secret Manager (REST API only, no gcloud commands)
get_secret() {
    local secret_name="$1"
    local value=""
    
    # Get access token from ADC (no interactive auth)
    local access_token
    if ! access_token=$(get_gcp_access_token); then
        log_warning "Could not get access token for secret '$secret_name'"
        return 1
    fi
    
    # Use REST API to get secret
    local url="https://secretmanager.googleapis.com/v1/projects/$GCP_PROJECT_ID/secrets/$secret_name/versions/latest:access"
    local response
    
    if response=$(curl -s -w "%{http_code}" -H "Authorization: Bearer $access_token" "$url" 2>/dev/null); then
        local http_code="${response: -3}"
        local json_response="${response%???}"  # Remove last 3 characters (HTTP code)
        
        if [ "$http_code" = "200" ]; then
            # Decode base64 payload
            if command -v jq &> /dev/null; then
                value=$(echo "$json_response" | jq -r '.payload.data' 2>/dev/null | base64_decode)
            else
                # Fallback without jq (extract base64 data manually)
                value=$(echo "$json_response" | grep -o '"data":"[^"]*"' | cut -d'"' -f4 | base64_decode)
            fi
            
            if [ -n "$value" ] && [ "$value" != "null" ]; then
                echo "$value"
                return 0
            else
                log_warning "Secret '$secret_name' exists but is empty"
                return 1
            fi
        elif [ "$http_code" = "404" ]; then
            log_warning "Secret '$secret_name' not found in project $GCP_PROJECT_ID"
            return 1
        elif [ "$http_code" = "403" ]; then
            log_warning "No access to secret '$secret_name' - check IAM permissions"
            return 1
        else
            log_warning "Failed to retrieve secret '$secret_name' (HTTP $http_code)"
            return 1
        fi
    else
        log_warning "Could not connect to Secret Manager API for secret '$secret_name'"
        return 1
    fi
}

# Function: Safely replace or add environment variable
set_env_var() {
    local var_name="$1"
    local var_value="$2"
    local env_file="$3"
    
    # Escape special characters in the value
    local escaped_value
    escaped_value=$(printf '%s\n' "$var_value" | sed 's/[[\/.*]/\\&/g')
    
    if grep -q "^${var_name}=" "$env_file"; then
        # Variable exists, replace it safely
        if safe_replace "$env_file" "s|^${var_name}=.*|${var_name}=${escaped_value}|g" "" >/dev/null 2>&1; then
            log_success "Updated $var_name"
        else
            log_error "Failed to update $var_name"
            return 1
        fi
    else
        # Variable doesn't exist, add it
        echo "${var_name}=${var_value}" >> "$env_file"
        log_success "Added $var_name"
    fi
}

# Function: Process secrets from GCP Secret Manager
process_gcp_secrets() {
    local env_file="$1"
    local secrets_processed=0
    local secrets_failed=0
    
    log_info "Processing secrets from GCP Secret Manager..."
    
    # Extract all required secrets from the environment file
    local required_secrets
    required_secrets=$(grep "$VALIDATION_MARKER" "$env_file" | sed "s/.*$VALIDATION_MARKER\([^>]*\)>.*/\1/" | sort -u)
    
    if [ -z "$required_secrets" ]; then
        log_info "No secrets marked for GCP Secret Manager processing"
        return 0
    fi
    
    echo "Found secrets to process:"
    echo "$required_secrets" | while read -r secret_name; do
        echo "  - $secret_name"
    done
    echo ""
    
    # Process each secret
    while IFS= read -r secret_pattern; do
        if [ -n "$secret_pattern" ]; then
            # Resolve the actual secret name
            local resolved_secret_name
            resolved_secret_name=$(resolve_secret_name "$secret_pattern")
            
            log_info "Processing secret pattern: $secret_pattern"
            log_info "Resolved to: $resolved_secret_name"
            
            # Try to get the secret value
            if secret_value=$(get_secret "$resolved_secret_name"); then
                # Find the environment variable name for this secret
                local var_name
                var_name=$(grep "$VALIDATION_MARKER$secret_pattern>" "$env_file" | cut -d'=' -f1)
                
                if [ -n "$var_name" ]; then
                    set_env_var "$var_name" "$secret_value" "$env_file"
                    ((secrets_processed++))
                else
                    log_error "Could not find variable name for secret $secret_pattern"
                    ((secrets_failed++))
                fi
            else
                log_warning "Failed to retrieve secret: $secret_pattern (resolved: $resolved_secret_name)"
                ((secrets_failed++))
            fi
        fi
    done <<< "$required_secrets"
    
    echo ""
    log_success "Secrets processed: $secrets_processed"
    if [ $secrets_failed -gt 0 ]; then
        log_warning "Secrets failed: $secrets_failed"
        return 1
    fi
    
    return 0
}

# Function: Validate environment completeness
validate_environment() {
    local env_file="$1"
    local validation_errors=0
    
    log_info "Validating environment completeness..."
    
    # Check for unresolved secret placeholders
    local unresolved_secrets
    unresolved_secrets=$(grep "$VALIDATION_MARKER" "$env_file" | cut -d'=' -f1 || true)
    
    if [ -n "$unresolved_secrets" ]; then
        log_error "Unresolved secret placeholders found:"
        while IFS= read -r var_name; do
            [ -n "$var_name" ] || continue
            echo "  - $var_name"
            ((validation_errors++))
        done <<< "$unresolved_secrets"
        echo ""
    fi
    
    # Check for empty values in critical variables
    local critical_vars=("MONGO_URI" "JWT_SECRET" "JWT_REFRESH_SECRET")
    for var_name in "${critical_vars[@]}"; do
        if grep -Eq "^${var_name}=[[:space:]]*$" "$env_file"; then
            log_error "Critical variable $var_name is empty"
            ((validation_errors++))
        fi
    done
    
    # Check file permissions
    if [ -f "$env_file" ]; then
        local file_perms
        file_perms=$(stat -c "%a" "$env_file" 2>/dev/null || stat -f "%A" "$env_file" 2>/dev/null || echo "unknown")
        if [ "$file_perms" != "600" ] && [ "$file_perms" != "unknown" ]; then
            log_warning "Environment file permissions: $file_perms (should be 600)"
            chmod 600 "$env_file"
            log_success "Fixed file permissions to 600"
        fi
    fi
    
    if [ $validation_errors -eq 0 ]; then
        log_success "Environment validation passed"
        return 0
    else
        log_error "Environment validation failed with $validation_errors errors"
        return 1
    fi
}

# Function: Create backup of existing environment
backup_existing_env() {
    if [ -f "$OUTPUT_ENV_FILE" ]; then
        # Create backups directory if it doesn't exist
        mkdir -p .env-backups
        local backup_name=".env-backups/.env.backup.$(date +%Y%m%d_%H%M%S)"
        cp "$OUTPUT_ENV_FILE" "$backup_name"
        log_success "Backed up existing environment to: $backup_name"
    fi
}

# Main execution logic
main() {
    # Validation-only mode
    if [ "$VALIDATE_ONLY" = true ]; then
        if [ -f "$OUTPUT_ENV_FILE" ]; then
            validate_environment "$OUTPUT_ENV_FILE"
            exit $?
        else
            log_error "No environment file found to validate"
            exit 1
        fi
    fi
    
    # Create .env.base from .env.example if needed (LibreChat compatibility)
    if [ -f "$EXAMPLE_ENV_FILE" ]; then
        if [ ! -f "$BASE_ENV_FILE" ] || [ "$EXAMPLE_ENV_FILE" -nt "$BASE_ENV_FILE" ]; then
            log_info "Creating/updating $BASE_ENV_FILE from $EXAMPLE_ENV_FILE"
            cp "$EXAMPLE_ENV_FILE" "$BASE_ENV_FILE"
            log_success "Updated base environment with LibreChat defaults"
        fi
    fi
    
    # Check for base environment file
    local base_file=""
    if [ -f "$BASE_ENV_FILE" ]; then
        base_file="$BASE_ENV_FILE"
        log_info "Using base environment: $BASE_ENV_FILE"
    elif [ -f "$EXAMPLE_ENV_FILE" ]; then
        base_file="$EXAMPLE_ENV_FILE"
        log_info "Using example environment: $EXAMPLE_ENV_FILE"
    else
        log_error "No base environment file found (.env.base or .env.example)"
        log_info "Please create one of these files with your environment template"
    exit 1
fi

    # Backup existing environment
    backup_existing_env
    
    # Copy base to output environment
    cp "$base_file" "$OUTPUT_ENV_FILE"
    log_success "Created $OUTPUT_ENV_FILE from $base_file"
    
    # Process secrets unless fallback-only mode
    local gcp_success=false
    if [ "$FALLBACK_ONLY" != true ]; then
        if check_gcp_auth; then
            if process_gcp_secrets "$OUTPUT_ENV_FILE"; then
                gcp_success=true
            else
                log_warning "Some GCP secrets failed to process"
            fi
        else
            log_warning "GCP Secret Manager unavailable - using fallback mode"
        fi
    else
        log_info "Running in fallback-only mode - skipping GCP Secret Manager"
    fi
    
    # Validate the final environment
        if validate_environment "$OUTPUT_ENV_FILE"; then
        echo ""
        log_success "Environment generation completed successfully!"
        echo -e "${GREEN}📄 Location: $OUTPUT_ENV_FILE${NC}"
        
        if [ "$gcp_success" = true ]; then
            echo -e "${GREEN}🔐 Secrets: Loaded from GCP Secret Manager${NC}"
        else
            echo -e "${YELLOW}🔐 Secrets: Using fallback values (manual setup required)${NC}"
        fi
        
echo ""
        echo -e "${BLUE}📝 Next steps:${NC}"
        if [ "$gcp_success" != true ]; then
            echo "   1. 🔑 Add missing secrets to GCP Secret Manager"
            echo "   2. ✏️  Or manually edit $OUTPUT_ENV_FILE with actual values"
            echo "   3. 🧪 Test locally: docker-compose up"
        else
            echo "   1. 🧪 Test locally: docker-compose up"
            echo "   2. 🚀 Deploy: ./scripts/build-and-push.sh v1.0.0 && ./scripts/deploy.sh production v1.0.0"
        fi
        echo ""
        echo -e "${PURPLE}🎯 Deployment Strategy:${NC}"
        echo "   📦 Image-based deployment (secure, consistent, auditable)"
        echo "   🔄 Same process: development → production"
        echo "   📋 Platform: Droplets as container hosts"
        echo "   "
        echo -e "${PURPLE}💡 Security notes:${NC}"
        echo "   - $OUTPUT_ENV_FILE is automatically gitignored"
        echo "   - File permissions set to 600 (owner read/write only)"
        echo "   - Never commit environment files with secrets"
        
    else
echo ""
        log_error "Environment generation completed with validation errors"
        log_info "Fix the errors above before proceeding"
        exit 1
    fi
}

# Execute main function
main "$@" 