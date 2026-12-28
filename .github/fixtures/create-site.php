<?php
// Test content for smoke.sh and test-upgrade.sh: a public site with the welcome
// page Omeka adds to it, and one item. Run inside the php container:
//   php create-site.php <slug> <item title>     prints the item's ID
require '/var/www/html/bootstrap.php';
$services = Omeka\Mvc\Application::init(require OMEKA_PATH . '/application/config/application.config.php')
    ->getServiceManager();
$admin = $services->get('Omeka\EntityManager')->getRepository('Omeka\Entity\User')->findOneBy(['role' => 'global_admin']);
$services->get('Omeka\AuthenticationService')->getStorage()->write($admin);
$api = $services->get('Omeka\ApiManager');
[, $slug, $title] = $argv;
$site = $api->create('sites', [
    'o:title' => $slug,
    'o:slug' => $slug,
    'o:theme' => 'default',
    'o:is_public' => true,
])->getContent();
$property = $api->searchOne('properties', ['term' => 'dcterms:title'])->getContent();
$item = $api->create('items', [
    'o:is_public' => true,
    'o:site' => [['o:id' => $site->id()]],
    'dcterms:title' => [['type' => 'literal', 'property_id' => $property->id(), '@value' => $title]],
])->getContent();
echo $item->id(), "\n";
