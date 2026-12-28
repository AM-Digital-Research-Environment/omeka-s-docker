<?php
/**
 * Omeka settings that come from .env (outgoing mail, sessions, page cache).
 *
 * Baked into the image as config/stack.config.php and loaded right before
 * config/local.config.php (see the Dockerfile), so it works with any
 * OMEKA_LOCAL_CONFIG and whatever that file sets wins. Returns nothing for a
 * variable that is unset, which leaves Omeka's own default in place.
 */
return (static function (): array {
    $env = static function (string $name): string {
        $value = getenv($name);
        return $value === false ? '' : trim($value);
    };
    $config = [];

    $lifetime = $env('OMEKA_SESSION_LIFETIME');
    if ($lifetime !== '') {
        $config['session']['config']['gc_maxlifetime'] = (int) $lifetime;
    }

    if ($env('OMEKA_SAVE_EMPTY_SESSIONS') !== 'true') {
        $listener = 'OmekaStack\\AnonymousVisitors';
        $pageCacheSeconds = (int) $env('PAGE_CACHE_SECONDS');
        $config['listeners'][] = $listener;
        $config['service_manager']['factories'][$listener] = static function () use ($listener, $pageCacheSeconds) {
            require_once __DIR__ . '/AnonymousVisitors.php';
            return new $listener($pageCacheSeconds);
        };
    }

    if ($env('OMEKA_MAIL_FROM') !== '') {
        $config['mail']['default_message_options']['from'] = $env('OMEKA_MAIL_FROM');
    }

    if ($env('OMEKA_SMTP_HOST') !== '') {
        $security = $env('OMEKA_SMTP_SECURITY') ?: 'tls';
        $options = [
            'name' => $env('OMEKA_SMTP_HELO') ?: 'localhost',
            'host' => $env('OMEKA_SMTP_HOST'),
            'port' => (int) ($env('OMEKA_SMTP_PORT') ?: ['tls' => 587, 'ssl' => 465, 'none' => 25][$security] ?? 587),
            'connection_config' => $security === 'none' ? [] : ['ssl' => $security],
        ];
        if ($env('OMEKA_SMTP_USERNAME') !== '') {
            $file = $env('OMEKA_SMTP_PASSWORD_FILE');
            // Not trimmed on the left: only the newline an editor adds is noise.
            $password = $file !== ''
                ? rtrim((string) file_get_contents($file), "\r\n")
                : (string) getenv('OMEKA_SMTP_PASSWORD');
            $options['connection_class'] = 'login';
            $options['connection_config'] += [
                'username' => $env('OMEKA_SMTP_USERNAME'),
                'password' => $password,
            ];
        }
        $config['mail']['transport'] = ['type' => 'smtp', 'options' => $options];
    }

    return $config;
})();
