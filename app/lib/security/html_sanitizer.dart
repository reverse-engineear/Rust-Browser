// Conservative HTML sanitizer for untrusted markup such as browser error
// pages, extension-generated HTML and embedded `srcdoc` fragments.
//
// It intentionally keeps a small safe subset of HTML: text, links, images and
// basic structural/formatting elements, plus form controls when `allowForms`
// is enabled. Scripts, event handler attributes, dangerous URL schemes,
// srcdoc iframes, plugins (`<object>`/`<embed>`) and CSS expression tricks are
// removed. It is not intended to sanitize every normal web page.

const Set<String> _allowedTags = {
  'a',
  'abbr',
  'article',
  'aside',
  'b',
  'blockquote',
  'br',
  'caption',
  'center',
  'cite',
  'code',
  'col',
  'colgroup',
  'dd',
  'del',
  'details',
  'div',
  'dl',
  'dt',
  'em',
  'figcaption',
  'figure',
  'font',
  'footer',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'header',
  'hr',
  'i',
  'img',
  'ins',
  'kbd',
  'li',
  'main',
  'mark',
  'nav',
  'ol',
  'p',
  'pre',
  'q',
  's',
  'samp',
  'section',
  'small',
  'span',
  'strike',
  'strong',
  'sub',
  'summary',
  'sup',
  'table',
  'tbody',
  'td',
  'tfoot',
  'th',
  'thead',
  'time',
  'title',
  'tr',
  'u',
  'ul',
  'var',
  'wbr',
  'html',
  'head',
  'body',
};

const Set<String> _formTags = {
  'form',
  'label',
  'input',
  'button',
  'select',
  'option',
  'optgroup',
  'textarea',
  'fieldset',
  'legend',
  'datalist',
  'output',
  'progress',
  'meter',
};

const Set<String> _voidTags = {
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

const Set<String> _dangerousContentTags = {
  'script',
  'object',
  'applet',
  'embed',
  'noscript',
};

const Set<String> _urlAttributes = {
  'href',
  'src',
  'action',
  'formaction',
  'poster',
  'background',
  'cite',
  'data',
  'xlink:href',
  'longdesc',
  'usemap',
  'manifest',
  'srcset',
};

/// Removes script/dangerous markup from [html].
///
/// When [allowForms] is false (the default) `<form>` and form controls are
/// stripped while surrounding text is retained. Safe markup such as links,
/// images and normal text is preserved.
String sanitizeHtml(String html, {bool allowForms = false}) {
  if (html.isEmpty) return html;
  final out = StringBuffer();
  var i = 0;
  final n = html.length;

  while (i < n) {
    final lt = html.indexOf('<', i);
    if (lt < 0) {
      out.write(html.substring(i));
      break;
    }
    if (lt > i) out.write(html.substring(i, lt));

    if (html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      i = end < 0 ? n : end + 3;
      continue;
    }

    final tagEnd = _findTagEnd(html, lt);
    if (tagEnd < 0) {
      out.write(html.substring(lt));
      break;
    }
    final rawTag = html.substring(lt, tagEnd + 1);
    var next = tagEnd + 1;

    if (rawTag.startsWith('<!') || rawTag.startsWith('<?')) {
      // Keep doctype declarations; drop processing instructions / bogus
      // declarations.
      final lower = rawTag.toLowerCase();
      if (lower.startsWith('<!doctype')) out.write(rawTag);
      i = next;
      continue;
    }

    final parsed = _parseTag(rawTag);
    if (parsed == null) {
      // A stray '<' is harmless text.
      out.write('&lt;');
      i = lt + 1;
      continue;
    }

    final name = parsed.name;
    final isClosing = parsed.isClosing;

    // remove entire raw-content / plugin elements.
    if (_dangerousContentTags.contains(name)) {
      if (isClosing || _voidTags.contains(name) || parsed.selfClosing) {
        i = next;
        continue;
      }
      final closeEnd = _findClosingTagEnd(html, next, name);
      i = closeEnd < 0 ? n : closeEnd;
      continue;
    }

    if (name == 'style') {
      if (isClosing || parsed.selfClosing) {
        i = next;
        continue;
      }
      final close = _findRawClosingTag(html, next, 'style');
      final cssEnd = close == null ? n : close.start;
      final css = html.substring(next, cssEnd);
      out.write('<style>${_scrubInlineCss(css)}</style>');
      i = close == null ? n : close.end;
      continue;
    }

    if (name == 'iframe') {
      final attrs = _parseAttributes(parsed.attrsRaw);
      final src = _attributeValue(attrs, 'src');
      final hasSrcdoc = attrs.any((a) => a.name.toLowerCase() == 'srcdoc');
      if (!isClosing &&
          (hasSrcdoc || (src != null && _isDangerousUrl(src)))) {
        if (parsed.selfClosing) {
          i = next;
        } else {
          final closeEnd = _findClosingTagEnd(html, next, 'iframe');
          i = closeEnd < 0 ? n : closeEnd;
        }
        continue;
      }
      if (isClosing) {
        out.write(rawTag);
        i = next;
        continue;
      }
      final sanitized = _sanitizeOpenTag(
        'iframe',
        parsed.attrsRaw,
        parsed.selfClosing,
        allowForms: allowForms,
      );
      out.write(sanitized);
      i = next;
      continue;
    }

    if (name == 'meta' || name == 'base' || name == 'link') {
      // Strip document-level navigation/refresh hooks from untrusted markup.
      i = next;
      continue;
    }

    final allowed = _allowedTags.contains(name) ||
        (allowForms && _formTags.contains(name));
    if (!allowed) {
      // Drop the tag but keep any inner text/content.
      i = next;
      continue;
    }

    if (isClosing) {
      if (_voidTags.contains(name)) {
        i = next;
        continue;
      }
      out.write('</$name>');
      i = next;
      continue;
    }

    final tagText = _sanitizeOpenTag(
      name,
      parsed.attrsRaw,
      parsed.selfClosing || _voidTags.contains(name),
      allowForms: allowForms,
    );
    out.write(tagText);

    // Raw text elements that can contain markup-looking text.
    if (name == 'textarea' && !parsed.selfClosing) {
      final close = _findRawClosingTag(html, next, 'textarea');
      final text = close == null ? html.substring(next) : html.substring(next, close.start);
      out.write(_escapeTextForRawElement(text));
      if (close != null) {
        out.write('</textarea>');
        next = close.end;
      } else {
        next = n;
      }
    }
    i = next;
  }
  return out.toString();
}

class _RawClose {
  final int start;
  final int end;
  const _RawClose(this.start, this.end);
}

_RawClose? _findRawClosingTag(String html, int from, String tag) {
  final re = RegExp('</$tag\\s*>', caseSensitive: false);
  final m = re.firstMatch(html.substring(from));
  if (m == null) return null;
  return _RawClose(from + m.start, from + m.end);
}

int _findClosingTagEnd(String html, int from, String tag) {
  final re = RegExp('</$tag\\s*>', caseSensitive: false);
  final m = re.firstMatch(html.substring(from));
  if (m == null) return -1;
  return from + m.end;
}

int _findTagEnd(String html, int start) {
  var quote = '';
  for (var i = start + 1; i < html.length; i++) {
    final ch = html[i];
    if (quote.isNotEmpty) {
      if (ch == quote) quote = '';
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      continue;
    }
    if (ch == '>') return i;
    // A new tag start before '>' means the previous '<' was plain text.
    if (ch == '<' && i > start + 1) return -1;
  }
  return -1;
}

class _ParsedTag {
  final String name;
  final bool isClosing;
  final bool selfClosing;
  final String attrsRaw;
  const _ParsedTag({
    required this.name,
    required this.isClosing,
    required this.selfClosing,
    required this.attrsRaw,
  });
}

_ParsedTag? _parseTag(String rawTag) {
  var inner = rawTag.substring(1, rawTag.length - 1).trim();
  if (inner.isEmpty) return null;
  var isClosing = false;
  if (inner.startsWith('/')) {
    isClosing = true;
    inner = inner.substring(1).trimLeft();
  } else if (inner.startsWith('!')) {
    return null;
  }
  final nameMatch = RegExp(r'^([A-Za-z][A-Za-z0-9:-]*)').firstMatch(inner);
  if (nameMatch == null) return null;
  final name = nameMatch.group(1)!.toLowerCase();
  var rest = inner.substring(nameMatch.end);
  var selfClosing = false;
  final trimmedRest = rest.trimRight();
  if (trimmedRest.endsWith('/')) {
    selfClosing = true;
    rest = trimmedRest.substring(0, trimmedRest.length - 1);
  }
  return _ParsedTag(
    name: name,
    isClosing: isClosing,
    selfClosing: selfClosing,
    attrsRaw: rest,
  );
}

class _Attr {
  final String name;
  final String? value;
  const _Attr(this.name, this.value);
}

List<_Attr> _parseAttributes(String raw) {
  final attrs = <_Attr>[];
  final re = RegExp(
    r'''([^\s=/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?''',
  );
  for (final m in re.allMatches(raw)) {
    final name = m.group(1)!;
    final value = m.group(2) ?? m.group(3) ?? m.group(4);
    attrs.add(_Attr(name, value));
  }
  return attrs;
}

String? _attributeValue(List<_Attr> attrs, String name) {
  final lower = name.toLowerCase();
  for (final attr in attrs) {
    if (attr.name.toLowerCase() == lower) return attr.value ?? '';
  }
  return null;
}

String _decodeForInspection(String value) {
  var out = value;
  // Repeatedly decode numeric and common named entities to catch obfuscation
  // such as `java&#x73;cript:`.
  for (var pass = 0; pass < 3; pass++) {
    final before = out;
    out = out.replaceAllMapped(
      RegExp(r'&#x([0-9a-fA-F]+);?'),
      (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      },
    );
    out = out.replaceAllMapped(
      RegExp(r'&#([0-9]+);?'),
      (m) {
        final code = int.tryParse(m.group(1)!);
        return code == null ? m.group(0)! : String.fromCharCode(code);
      },
    );
    out = out
        .replaceAll('&colon;', ':')
        .replaceAll('&tab;', '\t')
        .replaceAll('&newline;', '\n')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>');
    if (out == before) break;
  }
  return out;
}

bool _isDangerousUrl(String rawValue) {
  final decoded = _decodeForInspection(rawValue);
  final compact = decoded.replaceAll(RegExp(r'[\x00-\x20\x7f]+'), '').toLowerCase();
  if (compact.startsWith('javascript:')) return true;
  if (compact.startsWith('vbscript:')) return true;
  if (compact.startsWith('file:')) return true;
  if (compact.startsWith('data:')) {
    // Allow safe raster images in src attributes; block HTML/SVG/script data.
    final allowedImage = RegExp(
      r'^data:image/(png|jpe?g|gif|webp|bmp|avif);',
    ).hasMatch(compact);
    if (!allowedImage) return true;
    if (compact.contains('script') || compact.contains('<svg')) return true;
  }
  return false;
}

bool _isDangerousStyle(String value) {
  final compact = _decodeForInspection(value)
      .replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '')
      .replaceAll(RegExp(r'[\x00-\x20]+'), '')
      .toLowerCase();
  if (compact.contains('expression(')) return true;
  if (compact.contains('javascript:')) return true;
  if (compact.contains('vbscript:')) return true;
  if (compact.contains('-moz-binding')) return true;
  if (compact.contains('behavior:')) return true;
  if (compact.contains('@import')) return true;
  return false;
}

String _scrubInlineCss(String css) {
  var out = css.replaceAll(
    RegExp(r'expression\s*\([^)]*\)', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(r'''url\s*\(\s*["']?\s*(?:javascript|vbscript):[^)]*\)''',
        caseSensitive: false),
    'none',
  );
  out = out.replaceAll(
    RegExp(r'javascript\s*:', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(r'@import[^;]*;?', caseSensitive: false),
    '',
  );
  return out;
}

String _escapeAttributeValue(String value) {
  return value
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}

String _escapeTextForRawElement(String text) {
  return text.replaceAll('</textarea', '&lt;/textarea');
}

String _sanitizeOpenTag(
  String name,
  String attrsRaw,
  bool selfClosing, {
  required bool allowForms,
}) {
  final attrs = _parseAttributes(attrsRaw);
  final kept = StringBuffer();
  for (final attr in attrs) {
    final lowerName = attr.name.toLowerCase();
    if (lowerName.startsWith('on')) continue;
    if (lowerName == 'srcdoc') continue;
    if (lowerName == 'formaction' && !allowForms) continue;
    final value = attr.value;
    if (value != null) {
      if (_urlAttributes.contains(lowerName)) {
        // srcset is a comma separated list; reject if any candidate is bad.
        if (lowerName == 'srcset') {
          final bad = value.split(',').any((part) {
            final url = part.trim().split(RegExp(r'\s+')).first;
            return url.isNotEmpty && _isDangerousUrl(url);
          });
          if (bad) continue;
        } else if (_isDangerousUrl(value)) {
          continue;
        }
      }
      if (lowerName == 'style' && _isDangerousStyle(value)) continue;
      kept.write(' $lowerName="${_escapeAttributeValue(value)}"');
    } else {
      kept.write(' $lowerName');
    }
  }
  final slash = selfClosing ? ' /' : '';
  if (_voidTags.contains(name)) {
    return '<$name$kept>';
  }
  return '<$name$kept$slash>';
}

/// Convenience sanitizer for iframe `srcdoc` fragments.
String sanitizeSrcdocHtml(String html, {bool allowForms = false}) =>
    sanitizeHtml(html, allowForms: allowForms);
