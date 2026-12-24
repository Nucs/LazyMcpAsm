// conceptual.html.primary.js - what DocFX runs on docs/index.md before the template turns it into the page: it makes the
// list of contents from the headings and colours the code, so that the page needs no script for either.

/** One pass per language: groups are comment, string, number, keyword, name; what matches none stays plain. */
var languages = {
  asm: /(;[^\n]*)|('[^'\n]*'|&quot;.*?&quot;)|(\b(?:0x[0-9A-Fa-f]+|\d+)\b)|(^\s*(?:PROC|LEAVE_PROC|ENDPROC|FUNCTION|ENDFUNCTION|TEXT|struc|endstruc|section|global|extern|%\w+)\b)|(\b(?:r(?:ax|bx|cx|dx|si|di|bp|sp|[89]|1[0-5])d?|e(?:ax|bx|cx|dx|si|di)|al|cl|qword|dword|byte)\b|^\.\w+:)/gm,
  powershell: /(#[^\n]*)|('[^'\n]*'|&quot;.*?&quot;)|(\b\d+\b)|((?:^|\s)-{1,2}[A-Za-z][\w-]*)|(^\s*(?:irm|iex|claude|codex|dotnet|pwsh|node|git|npm|lazymcp|[A-Z][a-z]+-[A-Z]\w+)\b)/gm,
  json: /(\/\/[^\n]*)|(&quot;(?:\\.|(?!&quot;).)*?&quot;(?!\s*:))|(\b\d+\b|\btrue\b|\bfalse\b|\bnull\b)|(&quot;(?:\\.|(?!&quot;).)*?&quot;(?=\s*:))|(\b\B)/g,
  toml: /(#[^\n]*)|('[^'\n]*'|&quot;.*?&quot;)|(\b\d+\b)|(^\[[^\]]*\])|(^\s*\w+(?=\s*=))/gm
};

/**
 * Colours one code block.
 * @param {string} code The code as HTML text.
 * @param {string} language Its language as the Markdown names it.
 * @returns {string} The code with spans; unchanged for a language without rules.
 */
function coloured(code, language) {
  var rule = languages[language];
  if (!rule) return code;
  return code.replace(rule, function (all, comment, string, number, keyword, name) {
    // Truth, not `!== undefined`: DocFX's JavaScript engine gives '' for a group that took no part, in some patterns.
    var kind = comment ? 'c' : string ? 's' : number ? 'n' : keyword ? 'k' : 'v';
    var space = /^\s*/.exec(all)[0]; // a coloured space would only make the markup longer
    return space + '<span class="' + kind + '">' + all.slice(space.length) + '</span>';
  });
}

/**
 * Prepares the page.
 * @param {object} model DocFX's model of docs/index.md; `conceptual` is its HTML, front matter becomes members.
 * @returns {object} The model with `nav`, coloured code, and tables that can scroll by themselves.
 * @throws {Error} When the text names a figure that the front matter lacks; DocFX then fails the build.
 */
exports.transform = function (model) {
  /** Puts the page's figures in: {{size}} in the text is `size` in its front matter, so each is written down once. */
  function figure(all, name) {
    if (typeof model[name] !== 'string') throw new Error('docs/index.md uses {{' + name + '}}, which its front matter does not define');
    return model[name];
  }

  // [^>]* below: at this point DocFX's own attributes (sourcefile, sourcestartlinenumber) are still on every tag.
  model.nav = [];
  model.conceptual = model.conceptual
    .replace(/\{\{(\w+)\}\}/g, figure)
    .replace(/<h2 id="([^"]+)"[^>]*>([\s\S]*?)<\/h2>/g, function (all, id, title) {
      model.nav.push({ id: id, title: title.replace(/<[^>]+>/g, '') });
      return '<h2 id="' + id + '"><a href="#' + id + '">' + title + '</a></h2>';
    })
    .replace(/<pre><code class="lang-(\w+)"[^>]*>([\s\S]*?)<\/code><\/pre>/g, function (all, language, code) {
      return '<pre tabindex="0"><code>' + coloured(code, language) + '</code></pre>';
    })
    .replace(/<table[^>]*>/g, '<div class="wide" tabindex="0"><table>').replace(/<\/table>/g, '</table></div>');
  return model;
};
