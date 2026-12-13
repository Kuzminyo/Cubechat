// The rules a @name has to pass. The Dart twin is
// lib/features/cube_id/domain/cube_name.dart; both are pinned by
// test/fixtures/name-cases.json, so they cannot drift apart silently.

// Latin letters, digits, "_" and ".", 3–20 in all. A dot only between two
// other characters — never first, last or doubled.
const FORMAT = /^(?=.{3,20}$)[a-z0-9_]+(\.[a-z0-9_]+)*$/;

// The name without its dots. Dots do not make a new name: the registry
// refuses "kuz.minyo" while "kuzminyo" belongs to somebody else, and the
// lists below are matched against this, so "cube.chat" is reserved too.
export const bareName = (name) => name.replaceAll('.', '');

// Names that would let somebody pose as the project or as staff.
const RESERVED = new Set([
  'admin', 'administrator', 'root', 'support', 'help', 'helpdesk', 'official',
  'moderator', 'mod', 'staff', 'team', 'security', 'system', 'null', 'undefined',
  'cubechat', 'cube', 'cubeid', 'cube_id', 'apple', 'google', 'brave1',
]);

// Any name containing one of these is taken as posing as the project.
const RESERVED_PARTS = ['cubechat', 'admin', 'support', 'moderator'];

// Names are latin-only, so the filter's Cyrillic stems
// (lib/features/moderation/domain/profanity.dart) appear here transliterated.
// Matched as substrings: a name has no spaces to split words on.
const OBSCENE = [
  'fuck', 'shit', 'cunt', 'bitch', 'whore', 'slut', 'nigg', 'fagg', 'retard',
  'dickhead', 'asshole', 'bastard',
  'huy', 'hui', 'xuy', 'xui', 'pizd', 'pezd', 'blya', 'suka', 'suki', 'pidor',
  'pidar', 'gandon', 'mudak', 'eblan', 'zalup', 'shluh', 'shlyuh', 'kurva',
];

// Innocent words that contain a stem. Removed before the substring test, so
// "shiitake" passes and "shiitakeshit" still does not.
const INNOCENT = ['shiitake', 'scunthorpe', 'sukanya', 'bass', 'hui_ling', 'niggle'];

export function normalizeName(raw) {
  let s = String(raw ?? '').trim();
  if (s.startsWith('@')) s = s.slice(1);
  return s.toLowerCase();
}

export function nameProblem(name) {
  if (!FORMAT.test(name)) return 'invalid';
  const bare = bareName(name);
  if (RESERVED.has(bare)) return 'reserved';
  if (RESERVED_PARTS.some((part) => bare.includes(part))) return 'reserved';
  let scrubbed = bare;
  for (const word of INNOCENT) scrubbed = scrubbed.split(word).join('_');
  if (OBSCENE.some((stem) => scrubbed.includes(stem))) return 'reserved';
  return null;
}
