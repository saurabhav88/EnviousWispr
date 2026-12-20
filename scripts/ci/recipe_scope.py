"""One scope for both the changed files and the overnight experiments."""
import json
import subprocess

# The heart (architecture-rules.md FACT: heart-and-limbs): trigger, audio capture, ASR, text
# finalization and paste. Pipeline also holds limbs (polish, file import); it stays whole because
# the kernel and paste live there and a narrower list would need a file inventory to maintain.
CORE_PATHS = (
    "Sources/EnviousWisprAudio/",
    "Sources/EnviousWisprASR/",
    "Sources/EnviousWisprFluidAudioBridge/",
    "Sources/EnviousWisprTranscribeCpp/",
    "Sources/EnviousWisprPipeline/",
)


def check_parent(document, number, repo, battery):
    """Multi-PR work declares its parent explicitly. Never group by a title match."""
    if "parent_issue" not in document:
        return
    parent = document["parent_issue"]
    if type(parent) is not int or parent < 1:
        raise ValueError("parent_issue must be a positive issue number")
    if number is None:
        return
    result = subprocess.run(
        ["gh", "api", "--paginate", "--slurp",
         "repos/{owner}/{repo}/issues?state=open&labels=test-hardening&per_page=100"],
        cwd=repo, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError("could not read issue list for multi-PR work")
    for page in json.loads(result.stdout):
        for issue in page:
            if "pull_request" in issue or issue["number"] >= number:
                continue
            try:
                other = json.loads(battery.recipes_from_issue(issue["number"], repo))
            except battery.Refusal as error:
                if str(error).startswith("could not read issue "):
                    raise RuntimeError(str(error)) from error
                continue
            if isinstance(other, dict) and other.get("parent_issue") == parent:
                raise ValueError(f"for #{parent}, append new rows to #{issue['number']} and use its trailer")
