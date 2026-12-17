function replaceExactlyOnce(source, before, after, sourcePath) {
  const parts = source.split(before);
  if (parts.length !== 2) {
    throw new Error(`Unexpected URI-template source in ${sourcePath}`);
  }
  return parts.join(after);
}

export function fixUriTemplateSource(source, sourcePath) {
  const namesBefore = ".map(name => name.replace('*', '').trim())";
  const namesAfter = ".map(name => (name.endsWith('*') ? name.slice(0, -1) : name).trim())";
  const cleanNameBefore = "const cleanName = name.replace('*', '');";
  const cleanNameAfter = "const cleanName = name;";

  return replaceExactlyOnce(
    replaceExactlyOnce(source, namesBefore, namesAfter, sourcePath),
    cleanNameBefore,
    cleanNameAfter,
    sourcePath,
  );
}
