<?php
// The rules of _docker/AnonymousVisitors.php: which sessions it drops and which
// responses nginx may reuse. Runs in the php image, without Omeka's database:
//   docker run --rm -i --entrypoint sh <php image> -ec \
//     'cat > /tmp/test.php; php /tmp/test.php' < .github/scripts/test-anonymous-visitors.php
// PHP keeps no list of headers on the command line, so its built-in web server
// answers one request per case, each with stand-ins for Omeka's services.
use Laminas\Http\PhpEnvironment\{Request, Response};
use Laminas\Mvc\{ApplicationInterface, MvcEvent};
use Laminas\Router\Http\TreeRouteStack;
use Laminas\ServiceManager\ServiceManager;

// Every case is a new visitor's request for a public page, except for what it
// names. Expected: may nginx reuse the response, does the visitor get a cookie?
$cases = [
    'a public page' => [[], true, false],
    'a redirect' => [['status' => 302], true, false],
    'a redirect sent before the route is matched' => [['status' => 302, 'matched' => false], true, false],
    'not found' => [['status' => 404], false, false],
    'a form sent' => [['method' => 'POST'], false, false],
    'not a page of a site' => [['path' => '/login'], false, false],
    'the same, before the route is matched' => [['path' => '/login', 'status' => 302, 'matched' => false], false, false],
    'an address without a route' => [['path' => '/nowhere', 'status' => 302, 'matched' => false], false, false],
    'data, not a page' => [['headers' => ['Content-Type' => 'application/json']], false, false],
    'a page with its own Cache-Control' => [['headers' => ['Cache-Control' => 'no-store']], false, false],
    'a page that sets a cookie' => [['headers' => ['Set-Cookie' => 'choice=1']], false, false],
    'a page that stored something' => [['session' => ['csrf' => 'token']], false, true],
    'a visitor identified without a session' => [['identity' => true], false, false],
    'an update waiting for its migration' => [['status' => 302, 'migration' => true], false, false],
    'a database that is away' => [['status' => 302, 'installed' => false], false, false],
    'no session' => [['session' => null], false, false],
    'the page cache switched off' => [['seconds' => 0], false, false],
];

if (PHP_SAPI === 'cli') {
    $server = proc_open([PHP_BINARY, '-d', 'session.save_path=' . sys_get_temp_dir(), '-S', '127.0.0.1:8099', __FILE__],
        [1 => ['file', '/dev/null', 'w'], 2 => ['file', '/tmp/test-server.log', 'w']], $pipes);
    for ($i = 0; $i < 50 && !@fsockopen('127.0.0.1', 8099); $i++) {
        usleep(100000);
    }
    $failed = 0;
    foreach (array_keys($cases) as $number => $name) {
        [$case, $reusable, $cookie] = $cases[$name];
        $context = stream_context_create(['http' => [
            'method' => $case['method'] ?? 'GET', 'ignore_errors' => true, 'follow_location' => 0,
            'header' => "X-Case: $number", 'content' => '',
        ]]);
        $body = file_get_contents('http://127.0.0.1:8099' . ($case['path'] ?? '/s/one/page/welcome'), false, $context);
        $headers = implode("\n", $http_response_header ?? []);
        $actual = [str_contains($headers, "\nX-Accel-Expires: 60"), (bool) preg_match('/^Set-Cookie: visitor=/m', $headers)];
        $ok = $body === 'done' && $actual === [$reusable, $cookie];
        echo $ok ? 'ok   ' : 'FAIL ', $name, $ok ? '' : ": $body\n$headers", "\n";
        $failed += $ok ? 0 : 1;
    }
    proc_terminate($server);
    if ($failed) {
        readfile('/tmp/test-server.log');
    }
    exit($failed ? 1 : 0);
}

[$case] = array_values($cases)[(int) $_SERVER['HTTP_X_CASE']];
require '/var/www/html/vendor/autoload.php';
require getenv('LISTENER') ?: '/var/www/html/config/AnonymousVisitors.php';

$services = new ServiceManager(['services' => [
    'Omeka\AuthenticationService' => new class($case['identity'] ?? false) {
        public function __construct(private bool $identity) {}
        public function hasIdentity(): bool { return $this->identity; }
    },
    'Omeka\Status' => new class($case['installed'] ?? true, $case['migration'] ?? false) {
        public function __construct(private bool $installed, private bool $migration) {}
        public function isInstalled(): bool { return $this->installed; }
        public function needsVersionUpdate(): bool { return $this->migration; }
        public function needsMigration(): bool { return $this->migration; }
    },
]]);
$application = new class($services) implements ApplicationInterface {
    public function __construct(private ServiceManager $services) {}
    public function getServiceManager() { return $this->services; }
    public function getEventManager() { return null; }
    public function getRequest() { return null; }
    public function getResponse() { return null; }
    public function run() { return $this; }
};
$route = static fn (string $path, array $defaults) => ['type' => 'Segment', 'options' => ['route' => $path, 'defaults' => $defaults]];
$router = TreeRouteStack::factory(['routes' => [
    'site' => $route('/s/:site-slug/page/:page', ['__SITE__' => true]),
    'login' => $route('/login', []),
]]);
$request = new Request();
$response = new Response();
$response->setStatusCode($case['status'] ?? 200);
$response->getHeaders()->addHeaders($case['headers'] ?? []);
$event = (new MvcEvent())->setApplication($application)->setRequest($request)->setResponse($response)->setRouter($router);
if ($case['matched'] ?? true) {
    $event->setRouteMatch($router->match($request));
}
$session = array_key_exists('session', $case) ? $case['session'] : [];
if ($session !== null) {
    session_name('visitor');
    session_start();
    $_SESSION = ['__Laminas' => ['_REQUEST_ACCESS_TIME' => microtime(true), '_VALID' => []]] + $session;
}
(new OmekaStack\AnonymousVisitors($case['seconds'] ?? 60))->onFinish($event);
echo 'done';
