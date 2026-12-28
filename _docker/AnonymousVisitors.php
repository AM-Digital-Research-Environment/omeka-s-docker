<?php
namespace OmekaStack;

use Laminas\EventManager\AbstractListenerAggregate;
use Laminas\EventManager\EventManagerInterface;
use Laminas\Http\PhpEnvironment\Request;
use Laminas\Http\PhpEnvironment\Response;
use Laminas\Mvc\MvcEvent;

/**
 * Keeps nothing about a visitor there is nothing to remember about.
 *
 * Omeka starts a session on every request. For someone who only reads, crawlers
 * included, that is a database row holding a timestamp, and a cookie pointing
 * at it: on a busy site over a hundred thousand rows a day, each one a write
 * to disk. This drops both when the session is new and still empty at the end
 * of the request. As soon as anything is stored in it (a login, a form's CSRF
 * token, a message, a module's own data) it is saved as always, and a session
 * that already exists is never touched.
 *
 * Such a response is the same for everybody, so this is also the place that
 * may allow nginx to reuse it: with PAGE_CACHE_SECONDS, a site's public pages
 * and redirects get an X-Accel-Expires header, which nginx (location =
 * /index.php) obeys and does not pass on. nginx stores nothing without it.
 *
 * Baked into the image as config/AnonymousVisitors.php and switched on in
 * config/stack.config.php; OMEKA_SAVE_EMPTY_SESSIONS=true switches it off.
 */
final class AnonymousVisitors extends AbstractListenerAggregate
{
    /** What Laminas itself keeps in every session. */
    private const BOOKKEEPING = ['_REQUEST_ACCESS_TIME' => true, '_VALID' => true];

    /** The same address leads everybody to the same place, or shows the same page. */
    private const REUSABLE_STATUS = [200, 301, 302];

    /** What PHP's session module sends; any other value is somebody's decision. */
    private const SESSION_CACHE_CONTROL = 'cache-control: no-store, no-cache, must-revalidate';

    public function __construct(private int $pageCacheSeconds = 0)
    {
    }

    public function attach(EventManagerInterface $events, $priority = 1)
    {
        // Right before Laminas sends the response, at -10000.
        $this->listeners[] = $events->attach(MvcEvent::EVENT_FINISH, [$this, 'onFinish'], -9999);
    }

    public function onFinish(MvcEvent $event): void
    {
        if (session_status() !== PHP_SESSION_ACTIVE || headers_sent() || !$this->isNewAndEmpty()) {
            return;
        }
        // Closes the session without writing it.
        session_abort();
        $this->removeSessionCookie();
        if ($this->pageCacheSeconds > 0 && $this->isPublicPage($event)) {
            header('X-Accel-Expires: ' . $this->pageCacheSeconds);
        }
    }

    /**
     * PHP sends the session cookie only with a new ID, so its presence is what
     * tells a session without a row from one that a visitor came back with.
     */
    private function isNewAndEmpty(): bool
    {
        if (!isset($_SESSION) || !is_array($_SESSION)
            || !array_filter(headers_list(), [$this, 'isSessionCookie'])) {
            return false;
        }
        $data = $_SESSION;
        $laminas = $data['__Laminas'] ?? [];
        unset($data['__Laminas']);
        return $data === [] && is_array($laminas) && array_diff_key($laminas, self::BOOKKEEPING) === [];
    }

    private function isSessionCookie(string $header): bool
    {
        return stripos($header, 'Set-Cookie: ' . session_name() . '=') === 0;
    }

    private function removeSessionCookie(): void
    {
        $cookies = array_filter(headers_list(), static fn ($header) => stripos($header, 'Set-Cookie:') === 0);
        header_remove('Set-Cookie');
        foreach ($cookies as $cookie) {
            if (!$this->isSessionCookie($cookie)) {
                header($cookie, false);
            }
        }
    }

    private function isPublicPage(MvcEvent $event): bool
    {
        $request = $event->getRequest();
        $response = $event->getResponse();
        if (!$request instanceof Request || !$response instanceof Response || !$request->isGet()
            || !in_array($response->getStatusCode(), self::REUSABLE_STATUS, true)) {
            return false;
        }
        // A module that sends an old address to the current one may answer before
        // Laminas has matched the route.
        $route = $event->getRouteMatch() ?? $event->getRouter()->match($request);
        $services = $event->getApplication()->getServiceManager();
        if (!$route?->getParam('__SITE__') || $services->get('Omeka\AuthenticationService')->hasIdentity()) {
            return false;
        }
        // Until an update's migration has run, Omeka sends every page to
        // /maintenance. That must not outlast it.
        $omeka = $services->get('Omeka\Status');
        if (!$omeka->isInstalled() || ($omeka->needsVersionUpdate() && $omeka->needsMigration())) {
            return false;
        }
        // Set by a controller or a module: it knows better.
        $headers = $response->getHeaders();
        if ($headers->has('Cache-Control') || $headers->has('Expires') || $headers->has('Set-Cookie')) {
            return false;
        }
        foreach (headers_list() as $header) {
            if (stripos($header, 'Set-Cookie:') === 0
                || (stripos($header, 'Cache-Control:') === 0 && strtolower($header) !== self::SESSION_CACHE_CONTROL)) {
                return false;
            }
        }
        // PHP adds "text/html" itself when nothing else was set.
        $type = $headers->get('Content-Type');
        return !$type || stripos($type->getFieldValue(), 'text/html') === 0;
    }
}
