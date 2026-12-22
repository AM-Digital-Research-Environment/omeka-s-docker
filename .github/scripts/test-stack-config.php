<?php
// Checks what _docker/stack.config.php makes of the environment. No Omeka needed.
$load = static function (array $env): array {
    foreach (['OMEKA_SESSION_LIFETIME', 'OMEKA_MAIL_FROM', 'OMEKA_SMTP_HOST', 'OMEKA_SMTP_PORT', 'OMEKA_SMTP_SECURITY',
        'OMEKA_SMTP_USERNAME', 'OMEKA_SMTP_PASSWORD', 'OMEKA_SMTP_PASSWORD_FILE', 'OMEKA_SMTP_HELO'] as $name) {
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
    $actual = $load($env);
    $ok = $actual == $expected;
    echo $ok ? 'ok   ' : 'FAIL ', $name, "\n";
    if (!$ok) {
        $failed++;
        var_export($actual);
    }
}
unlink($secret);
exit($failed ? 1 : 0);
