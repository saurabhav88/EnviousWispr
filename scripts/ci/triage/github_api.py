"""Read-only GitHub client. Never print untrusted response bodies."""
import json
import subprocess

REPO = "saurabhav88/EnviousWispr"
MAINTAINERS = {"OWNER", "MEMBER", "COLLABORATOR"}


def api(path, *args):
    command = ["gh", "api", path, *args]
    result = subprocess.run(command, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError("GitHub request failed. Check access and rate limits.")
    return json.loads(result.stdout)


def pages(path):
    return [item for page in api(f"repos/{REPO}/{path}", "--paginate", "--slurp") for item in page]


def graphql(selection, **variables):
    query = 'query {repository(owner:"saurabhav88", name:"EnviousWispr") {' + selection + '}}'
    for name, value in variables.items():
        query = query.replace("$" + name, json.dumps(value))
    response = api("graphql", "-f", "query=" + query)
    if response.get("errors"):
        raise RuntimeError("Incomplete GitHub response")
    return response["data"]["repository"]


def connection(parent, field, fetch):
    part = parent[field]
    while True:
        yield from part["nodes"]
        info = part["pageInfo"]
        if not info["hasNextPage"]:
            break
        part = fetch(info["endCursor"])


PAGE = 'pageInfo { hasNextPage endCursor }'
COMMENTS = 'comments(first:100) {' + PAGE + ' nodes {body authorAssociation createdAt author{login}}}'


def issues(label):
    """Include closed issues and long conversations, including nested comment pages."""
    def fetch(cursor):
        return graphql('issues(labels:[$label],first:100,after:$cursor){' + PAGE +
                       ' nodes { number title body state createdAt closedAt authorAssociation author{login} ' +
                       COMMENTS + '}}', label=label, cursor=cursor)["issues"]

    for item in connection({"issues": fetch(None)}, "issues", fetch):
        def more(cursor):
            return graphql('issue(number:$number){' + COMMENTS.replace('first:100', 'first:100,after:$cursor')
                           + '}', number=item["number"], cursor=cursor)["issue"]["comments"]
        item["comments"] = list(connection(item, "comments", more))
        yield item
