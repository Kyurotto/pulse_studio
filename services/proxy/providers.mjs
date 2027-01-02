// Allowlisted provider search endpoints. Never proxy arbitrary URLs.
export const PROVIDERS = {
  itunes: {
    url: 'https://itunes.apple.com/search',
    params: (q, limit, options = {}) => ({
      term: q,
      limit,
      media: 'music',
      entity: options.entity ?? 'song',
      ...(options.country ? { country: options.country } : {}),
    }),
  },
  deezer: {
    url: 'https://api.deezer.com/search',
    params: (q, limit) => ({ q, limit }),
  },
  saavn: {
    url: 'https://saavn.sumit.co/api/search/songs',
    params: (q, limit) => ({ query: q, limit }),
  },
};

export const ITUNES_SEARCH_ENTITIES = new Set([
  'song',
  'album',
  'musicArtist',
  'musicTrack',
]);

export const ITUNES_LOOKUP_ENTITIES = new Set([
  'song',
  'album',
  'musicArtist',
]);

export const MAX_QUERY_CHARS = 120;
export const MAX_LIMIT = 50;
export const MAX_LOOKUP_LIMIT = 200;
export const MAX_LOOKUP_IDS = 50;
