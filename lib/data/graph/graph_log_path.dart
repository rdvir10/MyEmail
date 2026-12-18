/// A Graph request's path as the log may say it: every part that is not a
/// word of Graph's own (`me`, `mailFolders`, `childFolders`, `$batch`)
/// made `{id}`.
///
/// The log said the path whole, and a path carries folder and message ids,
/// and for a shared mailbox its address. Which kind of request Microsoft
/// turned away is what the log is for: `GET /v1.0/me/mailFolders/{id}/
/// childFolders` says it. Graph's ids are long runs of letters, digits and
/// signs, an address has an @, and Graph's own words are letters alone,
/// a cast's dots aside.
String graphPathForLog(Uri uri) => '/${[
      for (final part in uri.pathSegments)
        part == 'v1.0' || part == 'beta' || _word.hasMatch(part)
            ? part
            : '{id}',
    ].join('/')}';

final _word = RegExp(r'^\$?[A-Za-z][A-Za-z.]{0,39}$');
