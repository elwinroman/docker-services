#!/bin/bash

if [ ! -f .env ]; then
  cp .env.example .env
  echo ".env created from .env.example"
else
  echo ".env already exists; leaving it unchanged"
fi

if [ "${FORCE:-}" = "true" ]; then
  echo "FORCE=true set; skipping credential validation"
  exit 0
fi

if grep -q "<cambiar-" .env; then
  echo "WARNING: .env still contains the placeholder password '<cambiar-password>'."
  echo "Set RABBITMQ_DEFAULT_PASS in .env before launching the broker."
  echo "To skip this check, run: FORCE=true bash 00_init.sh"
  exit 1
fi

echo "Credentials look configured"
