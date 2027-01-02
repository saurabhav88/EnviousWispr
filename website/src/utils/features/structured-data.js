// JSON-LD builders for the features launch pages (#2816): WebPage and
// BreadcrumbList on every page, ItemList on the directory. Same convention as
// speech-to-text-mac.astro and compare/index.astro: built in frontmatter,
// injected through the head slot.
import { catalog } from '../../data/site-navigation.js';
import { APP_REF, ORG_REF } from '../../data/entities.js';

const SITE = 'https://enviouswispr.com';

const NON_FEATURE_PATHS = new Set([
  '/features/',
  '/windows/',
  '/android/',
  '/downloads/',
  '/meetings/',
  '/iphone/',
]);

export function webPage({ path, name, description, updated, about = APP_REF }) {
  const ref = Array.isArray(about) ? (about.length === 1 ? about[0] : about) : about;
  const doc = {
    '@context': 'https://schema.org',
    '@type': path === '/features/' ? 'CollectionPage' : 'WebPage',
    name,
    description,
    url: `${SITE}${path}`,
    dateModified: updated,
    isPartOf: { '@type': 'WebSite', name: 'EnviousWispr', url: `${SITE}/` },
    publisher: ORG_REF,
  };
  if (ref && (!Array.isArray(ref) || ref.length > 0)) doc.about = ref;
  return doc;
}

export function breadcrumbs(path, name) {
  const items = [{ '@type': 'ListItem', position: 1, name: 'Home', item: `${SITE}/` }];
  if (path.startsWith('/features/') && path !== '/features/') {
    items.push({ '@type': 'ListItem', position: 2, name: 'Features', item: `${SITE}/features/` });
  }
  items.push({ '@type': 'ListItem', position: items.length + 1, name, item: `${SITE}${path}` });
  return { '@context': 'https://schema.org', '@type': 'BreadcrumbList', itemListElement: items };
}

export function featureItemList() {
  const features = catalog.filter(
    (entry) =>
      !NON_FEATURE_PATHS.has(entry.path) &&
      !entry.nonFeature &&
      (entry.kind === undefined || entry.kind === 'feature'),
  );
  return {
    '@context': 'https://schema.org',
    '@type': 'ItemList',
    name: 'EnviousWispr features',
    itemListElement: features.map((entry, i) => ({
      '@type': 'ListItem',
      position: i + 1,
      name: entry.name,
      url: `${SITE}${entry.path}`,
    })),
  };
}

/** The catalog entry for a page path; throws so a typo fails the build. */
export function entryFor(path) {
  const entry = catalog.find((e) => e.path === path);
  if (!entry) throw new Error(`structured-data: ${path} is not in the catalog`);
  return entry;
}
