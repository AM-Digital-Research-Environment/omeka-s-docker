<?php
// Checks what _docker/stack.config.php makes of the environment. No Omeka needed.
$load = static function (array $env): array {
    foreach (['OMEKA_SESSION_LIFETIME', 'OMEKA_MAIL_FROM', 'OMEKA_SMTP_HOST', 'OMEKA_SMTP_PORT', 'OMEKA_SMTP_SECURITY',
        'OMEKA_SMTP_USERNAME', 'OMEKA_SMTP_PASSWORD', 'OMEKA_SMTP_PASSWORD_FILE', 'OMEKA_SMTP_HELO',
        'OMEKA_SAVE_EMPTY_SESSIONS', 'PAGE_CACHE_SECONDS'] as $name) {
        putenv(isset($env[$name]) ? "$name=$env[$name]" : $name);
    }
    return require __DIR__ . '/../../_docker/stack.config.php';
};
$secret = tempnam(sys_get_temp_dir(), 'smtp');
file_put_contents($secret, " p\$w'\"d \n");
$smtp = static fn (array $options): array => ['mail' => ['transport' => ['type' => 'smtp', 'options' => $options]]];
$cases = [
    'nothing set changes nothing' => [[], []],
    // Compose passes unset variables as empty strings.
    'empty is unset' => [['OMEKA_SMTP_HOST' => '', 'OMEKA_SESSION_LIFETIME' => '', 'OMEKA_MAIL_FROM' => ''], []],
    'lifetime and sender' => [
        ['OMEKA_SESSION_LIFETIME' => '86400', 'OMEKA_MAIL_FROM' => 'a@example.org'],
        ['session' => ['config' => ['gc_maxlifetime' => 86400]],
            'mail' => ['default_message_options' => ['from' => 'a@example.org']]],
    ],
    'relay without login' => [
        ['OMEKA_SMTP_HOST' => 'relay', 'OMEKA_SMTP_SECURITY' => 'none'],
        $smtp(['name' => 'localhost', 'host' => 'relay', 'port' => 25, 'connection_config' => []]),
    ],
    'STARTTLS with login' => [
        ['OMEKA_SMTP_HOST' => 'mx', 'OMEKA_SMTP_USERNAME' => 'u', 'OMEKA_SMTP_PASSWORD' => ' p ', 'OMEKA_SMTP_HELO' => 'site'],
        $smtp(['name' => 'site', 'host' => 'mx', 'port' => 587,
            'connection_config' => ['ssl' => 'tls', 'username' => 'u', 'password' => ' p '], 'connection_class' => 'login']),
    ],
    'implicit TLS, own port, password file' => [
        ['OMEKA_SMTP_HOST' => 'mx', 'OMEKA_SMTP_SECURITY' => 'ssl', 'OMEKA_SMTP_PORT' => '4465',
            'OMEKA_SMTP_USERNAME' => 'u', 'OMEKA_SMTP_PASSWORD_FILE' => $secret],
        $smtp(['name' => 'localhost', 'host' => 'mx', 'port' => 4465,
            'connection_config' => ['ssl' => 'ssl', 'username' => 'u', 'password' => " p\$w'\"d "], 'connection_class' => 'login']),
    ],
];
$failed = 0;
foreach ($cases as $name => [$env, $expected]) {
    // Without the listener for anonymous visitors, which the next cases cover.
    $actual = $load($env + ['OMEKA_SAVE_EMPTY_SESSIONS' => 'true']);
    $ok = $actual == $expected;
    echo $ok ? 'ok   ' : 'FAIL ', $name, "\n";
    if (!$ok) {
        $failed++;
        var_export($actual);
    }
}
$listener = 'OmekaStack\\AnonymousVisitors';
foreach ([
    'empty sessions are dropped by default' => [[], 0],
    'the page cache time reaches the listener' => [['PAGE_CACHE_SECONDS' => '60'], 60],
    'empty sessions can be kept' => [['OMEKA_SAVE_EMPTY_SESSIONS' => 'true', 'PAGE_CACHE_SECONDS' => '60'], null],
] as $name => [$env, $expected]) {
    $config = $load($env);
    $factory = $config['service_manager']['factories'][$listener] ?? null;
    $actual = $factory ? (new ReflectionFunction($factory))->getClosureUsedVariables()['pageCacheSeconds'] : null;
    $ok = $actual === $expected && ($config['listeners'] ?? []) === ($factory ? [$listener] : []);
    echo $ok ? 'ok   ' : 'FAIL ', $name, "\n";
    $failed += $ok ? 0 : 1;
}
unlink($secret);
exit($failed ? 1 : 0);
