<?php
// compose.analytics.yml: Matomo's code is read-only image content
// (/usr/src/matomo); everything Matomo writes goes to this volume instead:
// config/config.ini.php, config/config.php (entrypoint.sh), tmp/ and misc/.
// Matomo includes this file from index.php, piwik.php (matomo.php) and
// console before anything else.
define('PIWIK_USER_PATH', '/var/lib/matomo');
