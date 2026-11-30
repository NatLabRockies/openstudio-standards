#!/bin/bash
set -e

# Install Ruby gems.
if command -v ruby >/dev/null 2>&1; then
    if [ -f "Gemfile" ]; then
        echo "💎 Setting up Ruby bundle..."
        bundle config set path "./vendor/bundle"
        bundle install
        echo "  Ruby bundle installed"
    else
        echo "  Gemfile not found, skipping Ruby bundle setup"
    fi
else
    echo "  Ruby not found, skipping Ruby bundle setup"
fi

# Check if AWS credentials were mounted into the container
if [ -d "/home/vscode/.aws" ] && [ "$(ls -A /home/vscode/.aws 2>/dev/null)" ]; then
    echo "  AWS credentials found and mounted from host"

    # Test if AWS credentials actually work
    if aws sts get-caller-identity >/dev/null 2>&1; then
        echo "  AWS credentials are valid and working"
        AWS_ACCOUNT=$(aws sts get-caller-identity --query 'Account' --output text 2>/dev/null)
        AWS_USER=$(aws sts get-caller-identity --query 'Arn' --output text 2>/dev/null | rev | cut -d'/' -f1 | rev)
        AWS_REGION=$(aws configure get region 2>/dev/null || echo "not-set")
        if [ -n "$AWS_ACCOUNT" ]; then
            echo "  Connected to AWS Account: $AWS_ACCOUNT"
            echo "  User: $AWS_USER"
            echo "  Region: $AWS_REGION"
        fi
    else
        echo "  AWS credentials found but not working"
    fi
else
    echo "  No AWS credentials found. AWS credentials should be available at ~/.aws on the host system. If you are not using aws ignore this message."
fi
