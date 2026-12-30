"""Build isolated executables; never replace or launch the production image."""
import argparse
import subprocess
import tempfile
import json
import time
import hashlib
import os
import sys
import atexit
import importlib.util
from architecture_retention import FileLease, prune_runs
from pathlib import Path

package = Path(__file__).resolve().parents[1]
repo = package.parent


def resolve_git():
    """Locate git even when the launching environment omits it from PATH."""
    spec = importlib.util.spec_from_file_location(
        'aurora_build_provenance', package / 'tools/build_provenance.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module._git_executable()


git_executable = resolve_git()
# A fixture whose driver needs a synthetic provider cannot run in this
# isolated runner. Its python harness builds the fixture, starts the provider
# and asserts the provider round counts, so a mixed fixture list delegates
# instead of failing on a missing AURORA_CONTRACT_PROVIDER_BASE.
provider_harnesses = {

    'resume_tool_handoff_contracts': 'test_resume_tool_handoff.py',
    'recovery_graceful_ui_contracts': 'recovery_graceful_fixture.py',
    'auto_retry_duration_contracts': 'auto_retry_fixture.py',
    'actor_recovery_contracts': 'test_actor_recovery.py',
    'operation_dispatch_transport': 'test_operation_dispatch.py',
    'stop_admission_contracts': 'test_stop_admission.py',
    'input_recovery_ui_contracts': 'test_input_recovery.py',
}
parser = argparse.ArgumentParser()
parser.add_argument('--release', action='store_true', help='Measure optimized fixtures using release compiler flags')
parser.add_argument('--keep-runs', type=int, default=3, help='Retain this many completed runs, plus every active run')
parser.add_argument('--prune-only', action='store_true', help='Prune old architecture-check runs and exit')
parser.add_argument('fixtures', nargs='*', default=['liveness_contracts', 'execution_control_contracts', 'agent_baseline_contracts', 'preference_writer_contracts', 'architecture_contracts', 'presentation_contracts', 'chat_performance_contracts', 'background_chat_responsiveness_contracts', 'chat_consistency_smoke', 'history_preservation_contracts', 'journal_history_restore_contracts', 'tool_feedback_contracts', 'tool_feedback_ui_contracts', 'headless_pro_smoke', 'tools_test', 'execution_ui_contracts', 'flow_resilience_contracts', 'read_progress_contracts', 'read_progress_ui_contracts', 'image_latency_contracts', 'task_continuation_contracts', 'continuation_button_contracts', 'plan_receipt_contracts', 'plan_agent_ui_contracts', 'background_process_ui_smoke', 'export_reveal_ui_smoke', 'transcript_scroll_follow_contracts',
                       'source_background_guard', 'auto_retry_duration_contracts', 'developer_context_contracts', 'duplicate_launch_contracts', 'markdown_viewport_contracts', 'wrapped_code_selection_contracts', 'lazy_tool_group_contracts', 'image_history_performance_contracts',
                       'patch_sections_contracts', 'patch_sections_ui_contracts',
                       'repository_responsiveness_contracts', 'startup_responsiveness_contracts',
                       'transcript_rebuild_responsiveness_contracts',
                       'ui_tool_freeze_contracts',
                       'history_mailbox_contracts', 'snapshot_json_contracts', 'corrupt_restore_contracts', 'application_crash_restore_contracts',
                       'exit_checkpoint_contracts', 'composer_store_contracts', 'composer_suggestion_ui_contracts', 'followup_suggestions_ui_contracts', 'goal_mode_contracts', 'output_recovery_contracts', 'resilient_loop_contracts',
                       'natural_flow_contracts', 'plan_mode_contracts', 'plan_reminder_contracts', 'request_reminder_contracts', 'plan_continuity_contracts', 'diagnosis_intent_contracts', 'compaction_working_set_contracts', 'context_overflow_learning_contracts', 'goal_planning_contracts', 'continuation_ownership_contracts', 'queued_followup_contracts', 'request_scope_contracts', 'projection_cache_contracts', 'verification_revision_contracts', 'inline_verification_contracts', 'checked_run_contracts', 'repeat_call_contracts', 'repeat_stop_ui_contracts', 'retry_policy_contracts', 'tool_protocol_contracts', 'tool_resource_contracts', 'attachment_collection_contracts', 'orchestration_ownership_contracts', 'orchestrator_headless_smoke', 'actor_mailbox_contracts', 'conversation_projection_contracts', 'conversation_metadata_contracts', 'conversation_registry_contracts', 'conversation_job_contracts', 'actor_owner_performance_contracts', 'scheduler_shutdown_contracts', 'window_restore_contracts'])
parser.set_defaults(fixtures=parser.get_default('fixtures') + [

    'announced_action_contracts', 'active_observation_contracts', 'source_observation_contracts', 'shell_command_log_test',
    'failed_check_observation_contracts', 'continuation_recovery_contracts', 'stop_admission_contracts',
    'failed_check_guidance_contracts',
    'numerical_claims_contracts', 'numerical_grounding_contracts', 'read_only_diagnosis_contracts', 'observation_completion_contracts', 'simple_request_completion_contracts', 'youtube_transcript_contracts',
    'working_set_overflow_contracts', 'source_snapshot_contracts', 'filesystem_retry_contracts', 'acceptance_retry_contracts', 'native_assertion_contracts', 'desktop_route_contracts', 'research_completion_contracts', 'operation_dispatch_contracts', 'operation_dispatch_transport', 'webfetch_contracts', 'live_file_context_contracts', 'patch_payload_ui_contracts', 'composer_turn_queue_contracts', 'intent_scope_contracts', 'completion_integrity_contracts', 'completion_assessment_contracts', 'verification_obstacle_contracts', 'visible_progress_contracts', 'workspace_orientation_contracts', 'thread_history_safety_contracts'])
args = parser.parse_args()
if args.keep_runs < 1:
    parser.error('--keep-runs must be at least 1')
# The rebuild-button fixture requires an executable beneath the package's
# recipe. Each run still has a distinct filename and private artifact folder.
build_root = package / 'build'
build_root.mkdir(exist_ok=True)

def prune_architecture_runs(keep: int, current: Path | None = None) -> int:
    return prune_runs(build_root, keep, current)

if args.prune_only:
    removed = prune_architecture_runs(args.keep_runs)
    print(f'PRUNED {removed} old architecture-check run(s); kept {args.keep_runs}', flush=True)
    raise SystemExit(0)

directory = Path(tempfile.mkdtemp(prefix='architecture-checks-', dir=build_root))
run_lease = FileLease(directory / '.running.lock')
def finish_retention():
    run_lease.close()
    prune_architecture_runs(args.keep_runs)
atexit.register(finish_retention)
(directory / 'build').mkdir()
removed = prune_architecture_runs(args.keep_runs, directory)
if removed:
    print(f'PRUNED {removed} old architecture-check run(s); kept {args.keep_runs}', flush=True)
def source_fingerprint():
    digest = hashlib.sha256()
    roots = [package / 'source', package / 'shared', package / 'tests',
             repo / 'aurora-opencode-core/source', repo / 'vendor/aurora-d-0.4.5/source']
    for path in sorted(p for root in roots for p in root.rglob('*.d')):
        digest.update(str(path.relative_to(repo)).encode('utf-8'))
        digest.update(path.read_bytes())
    return digest.hexdigest()

fingerprint = source_fingerprint()
head = subprocess.check_output([git_executable, 'rev-parse', 'HEAD'],
                               cwd=repo, text=True).strip()
proof = {'sourceSha256': fingerprint, 'gitHead': head,
         'buildMode': 'optimized-with-assertions' if args.release else 'debug'}
print('ARTIFACTS', directory, 'SOURCE', fingerprint, flush=True)
env = dict(os.environ)
for fixture in ['filesystem_host', *args.fixtures]:
    if fixture in provider_harnesses and not env.get('AURORA_CONTRACT_PROVIDER_BASE'):
        harness = package / 'tests' / provider_harnesses[fixture]
        harness_output = directory / (fixture + '-harness') / 'result.json'
        print('HARNESS', fixture, 'via', harness.name, flush=True)

        subprocess.run([sys.executable, str(harness), '--build',
                        '--output', str(harness_output)],
                       cwd=package, check=True, timeout=900)
        subprocess.run([sys.executable, str(harness), '--output',
                        str(harness_output)],
                       cwd=package, check=True, timeout=900)
        print('PASS', fixture, 'LOG', harness_output.parent, flush=True)
        continue
    executable = directory / (fixture + '.exe')
    compile_command = [
        'dmd', '-i', '-verrors=20', '-lowmem',
        *(['-O', '-inline'] if args.release and fixture != 'filesystem_host' else []),
        '-I' + str(package / 'source'), '-I' + str(package / 'shared'),
        '-I' + str(package / 'tests'),
        '-I' + str(repo / 'aurora-opencode-core/source'),
        '-I' + str(repo / 'vendor/aurora-d-0.4.5/source'),
        '-J' + str(package / 'assets'), '-of' + str(executable),
        str(package / 'tests' / (fixture + '.d')),
        'user32.lib', 'gdi32.lib', 'shell32.lib', 'wininet.lib', 'winmm.lib',
    ]
    build_log = directory / (fixture + '.build.log')
    with build_log.open('w', encoding='utf-8') as log:
        result = subprocess.run(compile_command, cwd=directory,
                                timeout=900 if args.release else 300,
                                stdout=log, stderr=subprocess.STDOUT)
    if result.returncode:
        (directory / (fixture + '.result.json')).write_text(json.dumps({
            **proof, 'fixture': fixture, 'status': 'compile-failed',
            'exitCode': result.returncode, 'command': compile_command,
        }), encoding='utf-8')
        print('COMPILE FAILED', fixture, 'exitCode=', result.returncode, 'LOG', build_log, flush=True)
        print(build_log.read_text(encoding='utf-8', errors='replace')[-6000:], flush=True)
        raise SystemExit(1)
    # Linked fixtures are retained as evidence; their compiler intermediates
    # are reproducible and otherwise accumulate gigabytes during regression work.
    executable.with_suffix('.obj').unlink(missing_ok=True)
    if fixture == 'filesystem_host':
        env['AURORA_FILESYSTEM_HOST'] = str(executable)
        continue
    evidence = dict(proof, executableSha256=hashlib.sha256(executable.read_bytes()).hexdigest())
    print('RUN', fixture, flush=True)
    started = time.monotonic()
    log_path = directory / (fixture + '.log')
    try:
        with log_path.open('w', encoding='utf-8') as log:
            result = subprocess.run([str(executable)], cwd=directory,
                                    timeout=600,
                                    stdout=log, stderr=subprocess.STDOUT, env=env)
    except subprocess.TimeoutExpired:
        (directory / (fixture + '.result.json')).write_text(json.dumps({
            **evidence, 'fixture': fixture, 'status': 'timeout', 'seconds': time.monotonic() - started
        }), encoding='utf-8')
        print(log_path.read_text(encoding='utf-8', errors='replace')[-6000:], flush=True)
        raise
    (directory / (fixture + '.result.json')).write_text(json.dumps({
        **evidence, 'fixture': fixture, 'status': 'passed' if result.returncode == 0 else 'failed',
        'exitCode': result.returncode, 'seconds': time.monotonic() - started,
    }), encoding='utf-8')
    if result.returncode:
        print(log_path.read_text(encoding='utf-8', errors='replace')[-6000:], flush=True)
        raise SystemExit(result.returncode)
    if source_fingerprint() != fingerprint:
        raise SystemExit('Sources changed during verification; result requires a fresh run')
    print('PASS', fixture, 'LOG', log_path, flush=True)
