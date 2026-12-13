#!/usr/bin/env python3
'''Normalize SQL statements the way ProxySQL's query digest does.

ProxySQL stores one row per normalized statement in stats_mysql_query_digest.
The stored digest_text has comments removed, whitespace collapsed and every
literal (string or number) replaced by '?', so a hand-written LIKE pattern
built from the original file text never matches, and two statements written
with different whitespace share one digest row.

This helper reduces a statement and a digest_text to the same canonical form
(comments stripped, every run of whitespace removed, literals replaced by '?')
and matches digest rows by comparing the canonical forms. It is deliberately
dependency-free and runs on the controller.

Modes:
  sql_digest.py --file PATH            print the canonical form of a file
  sql_digest.py --text SQL             print the canonical form of a statement
  sql_digest.py --match --file PATH    read hostgroup<TAB>count<TAB>digest_text
  sql_digest.py --match --text SQL     lines on stdin, print matching
                                       hostgroup<TAB>count lines

--match exits 0 when at least one digest row matched and 1 otherwise.
'''

from __future__ import annotations

import argparse
import pathlib
import re
import sys

_STRING_LITERAL = re.compile(r"'(?:[^'\\]|\\.|'')*'|\"(?:[^\"\\]|\\.)*\"")
_NUMBER_LITERAL = re.compile(r'(?<![\w.$])[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?(?![\w.])')


def strip_comments(sql: str) -> str:
    '''Remove --, # and /* */ comments while keeping quoted text intact.'''
    out: list[str] = []
    index = 0
    length = len(sql)
    quote = ''
    while index < length:
        char = sql[index]
        if quote:
            out.append(char)
            if char == '\\' and quote != '`' and index + 1 < length:
                out.append(sql[index + 1])
                index += 2
                continue
            if char == quote:
                if index + 1 < length and sql[index + 1] == quote:
                    out.append(sql[index + 1])
                    index += 2
                    continue
                quote = ''
            index += 1
            continue
        if char in ("'", '"', '`'):
            quote = char
            out.append(char)
            index += 1
            continue
        if char == '-' and sql.startswith('--', index):
            newline = sql.find('\n', index)
            out.append(' ')
            if newline < 0:
                break
            index = newline + 1
            continue
        if char == '#':
            newline = sql.find('\n', index)
            out.append(' ')
            if newline < 0:
                break
            index = newline + 1
            continue
        if char == '/' and sql.startswith('/*', index):
            end = sql.find('*/', index + 2)
            out.append(' ')
            index = length if end < 0 else end + 2
            continue
        out.append(char)
        index += 1
    return ''.join(out)


def normalize(sql: str) -> str:
    '''Return the statement with literals as ? and single spaces between tokens.'''
    text = strip_comments(sql)
    text = _STRING_LITERAL.sub('?', text)
    text = _NUMBER_LITERAL.sub('?', text)
    text = re.sub(r'\s+', ' ', text).strip()
    return text.rstrip(';').rstrip()


def canonical(sql: str) -> str:
    '''Whitespace-free form: equal for two statements with the same digest.'''
    return re.sub(r'\s+', '', normalize(sql))


def match_rows(lines, target: str) -> dict[str, int]:
    totals: dict[str, int] = {}
    for line in lines:
        line = line.rstrip('\n')
        if not line or line.startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) < 3:
            continue
        hostgroup = parts[0].strip()
        count_text = parts[1].strip()
        digest_text = '\t'.join(parts[2:])
        if not hostgroup or not digest_text or digest_text in ('NULL', '\\N'):
            continue
        if canonical(digest_text) != target:
            continue
        try:
            count = int(float(count_text))
        except ValueError:
            count = 0
        totals[hostgroup] = totals.get(hostgroup, 0) + count
    return totals


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description='Canonicalize SQL text and match ProxySQL digest rows.',
    )
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('--file', help='read the statement from a file')
    source.add_argument('--text', help='statement text')
    parser.add_argument('--match', action='store_true',
                        help='read digest rows from stdin and print matching hostgroups')
    args = parser.parse_args(argv)

    if args.file:
        sql = pathlib.Path(args.file).read_text(encoding='utf-8')
    else:
        sql = args.text

    target = canonical(sql)
    if not args.match:
        print(target)
        return 0

    totals = match_rows(sys.stdin, target)
    if not totals:
        return 1
    for hostgroup in sorted(totals, key=lambda item: (len(item), item)):
        print(hostgroup + '\t' + str(totals[hostgroup]))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
