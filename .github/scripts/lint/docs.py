#!/usr/bin/env python3
"""Checks the map of the project, writes its index, and answers from it (docs.sh)."""
import datetime
import json
import pathlib
import re
import sys

import pyshacl
import rdflib
import yaml

ROOT = pathlib.Path(__file__).resolve().parents[3]
BASE = "https://github.com/Open-Blue/zig-runner/blob/main/"
ISSUES = "https://github.com/Open-Blue/zig-runner/issues/"
ONTOLOGY = ROOT / "docs/ontology"
INDEX = ROOT / "docs/README.md"
START, END = "<!-- docs.py writes from here -->\n", "<!-- to here -->\n"
PREFIXES = f"""
PREFIX zr: <{BASE}docs/ontology/vocabulary.ttl#>
PREFIX dcterms: <http://purl.org/dc/terms/>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
PREFIX skos: <http://www.w3.org/2004/02/skos/core#>
"""


def record(path, known):
    """A decision's header as JSON-LD; its title is the heading, its address the file."""
    found = re.match(r"---\n(.*?)\n---\n+# (\d+)\. ([^\n]+)\n", path.read_text(), re.S)
    if not found or not path.name.startswith(found[2].zfill(4) + "-"):
        sys.exit(f"{path.relative_to(ROOT)}: wants a header, then '# NUMBER. Title' with the file's number")
    head = yaml.safe_load(found[1])
    if unknown := head.keys() - known:
        sys.exit(f"{path.relative_to(ROOT)}: {', '.join(sorted(unknown))}: not in docs/ontology/decision.jsonld")
    if isinstance(head.get("date"), datetime.date):
        head["date"] = head["date"].isoformat()
    head["governs"] = [f"docs/ontology/map.ttl#{name}" for name in head.get("governs", [])]
    head["replaces"] = [f"docs/decisions/{name}.md" for name in head.get("replaces", [])]
    head["issues"] = [f"{ISSUES}{number}" for number in head.get("issues", [])]
    return {"@id": str(path.relative_to(ROOT)), "@type": "zr:Decision", "title": found[3], **head}


def load():
    graph = rdflib.Graph()
    for name in ("vocabulary.ttl", "map.ttl"):
        graph.parse(ONTOLOGY / name, format="turtle")
    context = json.loads((ONTOLOGY / "decision.jsonld").read_text())["@context"]
    records = [record(path, context.keys()) for path in sorted((ROOT / "docs/decisions").glob("[0-9]*.md"))]
    graph.parse(data=json.dumps({"@context": context, "@graph": records}), format="json-ld")
    return graph


def problems(graph):
    ok, _, text = pyshacl.validate(graph, shacl_graph=str(ONTOLOGY / "shapes.ttl"), shacl_graph_format="turtle")
    if not ok:
        yield text
    for (path,) in graph.query(PREFIXES + "SELECT DISTINCT ?p { ?c zr:implementedIn ?p } ORDER BY ?p"):
        if not (ROOT / path.removeprefix(BASE)).exists():
            yield f"docs/ontology/map.ttl: {path.removeprefix(BASE)} is not in the repository"


def index(graph):
    lines = ["## The parts of the runner", "", "| Part | What it does | Code | Decisions |", "|---|---|---|---|"]
    for part, label, does in graph.query(
        PREFIXES + "SELECT ?c ?l ?d { ?c a zr:Component ; rdfs:label ?l ; rdfs:comment ?d } ORDER BY ?l"
    ):
        code = sorted(p.removeprefix(BASE) for p in graph.objects(part, rdflib.URIRef(f"{BASE}docs/ontology/vocabulary.ttl#implementedIn")))
        links = ", ".join(f"[{pathlib.PurePath(p).name}](../{p})" for p in code)
        decided = ", ".join(f"[{number(d)}](decisions/{d.rsplit('/', 1)[1]})" for d in governing(graph, part))
        lines.append(f"| {label} | {does} | {links} | {decided} |")
    lines += ["", "## The words we use", "", "| Word | Meaning |", "|---|---|"]
    for label, means in graph.query(
        PREFIXES + "SELECT ?l ?d { ?c a zr:Concept ; skos:prefLabel ?l ; skos:definition ?d } ORDER BY ?l"
    ):
        lines.append(f"| {label} | {means} |")
    lines += ["", "## Decisions", "", "| | Decision | Status | Date |", "|---|---|---|---|"]
    for decision, title, status, date in graph.query(
        PREFIXES + "SELECT ?d ?t ?s ?w { ?d a zr:Decision ; dcterms:title ?t ; zr:status ?s ; dcterms:date ?w } ORDER BY ?d"
    ):
        lines.append(f"| {number(decision)} | [{title}](decisions/{decision.rsplit('/', 1)[1]}) | {status} | {date} |")
    return "\n".join(lines) + "\n"


def number(decision):
    return int(decision.rsplit("/", 1)[1][:4])


def governing(graph, part):
    query = PREFIXES + "SELECT ?d { ?d zr:governs ?c ; zr:status 'accepted' } ORDER BY ?d"
    return [row.d for row in graph.query(query, initBindings={"c": part})]


def why(graph, path):
    """The parts a file belongs to, and the decisions to read before changing it."""
    path = pathlib.Path(path).resolve().relative_to(ROOT)
    for owner in [path, *path.parents]:
        parts = list(graph.subjects(rdflib.URIRef(f"{BASE}docs/ontology/vocabulary.ttl#implementedIn"), rdflib.URIRef(BASE + str(owner))))
        for part in parts:
            print(f"{graph.value(part, rdflib.RDFS.label)}: {graph.value(part, rdflib.RDFS.comment)}")
            for decision in governing(graph, part):
                print(f"  {decision.removeprefix(BASE)}: {graph.value(decision, rdflib.DCTERMS.title)}")
        if parts:
            return
    print(f"{path}: not on the map (docs/ontology/map.ttl)")


def main():
    graph = load()
    if sys.argv[1:2] == ["why"]:
        return why(graph, sys.argv[2])
    found = list(problems(graph))
    if found:
        sys.exit("\n".join(found))
    text = INDEX.read_text()
    head, rest = text.split(START)
    fresh = head + START + "\n" + index(graph) + "\n" + END + rest.split(END)[1]
    if "--fix" in sys.argv:
        INDEX.write_text(fresh)
    elif fresh != text:
        sys.exit("docs/README.md is not what the map says: run .github/scripts/lint/docs.sh --fix")


if __name__ == "__main__":
    main()
