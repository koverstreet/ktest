#!/bin/bash
#
# Tests run with the stack tracer on: after each test, the deepest stack it
# reached - each frame, and the stack each used - for the worst case chains.
# Every function entry goes through ftrace, so it's slow.

. $(dirname $(readlink -e ${BASH_SOURCE[0]}))/test-libs.sh

config-timeout-multiplier 2

require-kernel-config STACK_TRACER

init_stack_tracer()
{
    echo 0 > /sys/kernel/tracing/stack_max_size
    echo 1 > /proc/sys/kernel/stack_tracer_enabled
}

# The test's deepest stack, then reset for the next test's
stack_tracer_report()
{
    local t=/sys/kernel/tracing

    echo "========= STACK  $1: $(cat $t/stack_max_size) bytes"
    cat $t/stack_trace
    echo 0 > $t/stack_max_size
}

ktest_after_test_hooks+=(stack_tracer_report)

call_base_test stack "$@"
