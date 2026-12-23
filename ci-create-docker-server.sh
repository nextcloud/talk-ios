#!/usr/bin/env bash
# Based on the script from Milen Pivchev in nextcloud/ios repository

# SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-3.0-or-later

# This script starts a nextcloud test instance

echo "Creating nextcloud instance for branch $SERVER_BRANCH..."

docker run --rm -d \
    --name $CONTAINER_NAME \
    -e SERVER_BRANCH=$SERVER_BRANCH \
    -p $SERVER_PORT:80 \
    ghcr.io/nextcloud/nextcloud-dev-php83:latest