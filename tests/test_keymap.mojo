"""Headless regression test for the evdev -> GLFW keycode table.

Locks the navigation cluster to the real linux/input-event-codes.h values:
an earlier table mapped evdev 104 (PAGEUP) to GLFW DOWN and left evdev
108 (DOWN) unmapped, so the Down key never reached the nav engine (and
PageUp navigated down)."""

from std.testing import assert_equal

from resources.keys import (
    evdev_to_glfw,
    KEY_UP,
    KEY_DOWN,
    KEY_LEFT,
    KEY_RIGHT,
    KEY_PAGE_UP,
    KEY_PAGE_DOWN,
    KEY_HOME,
    KEY_END,
    KEY_INSERT,
    KEY_DELETE,
    KEY_ENTER,
    KEY_ESCAPE,
    KEY_Q,
    KEY_A,
    KEY_Z,
    KEY_ZERO,
    KEY_SPACE,
)


def main() raises:
    # Navigation cluster — the codes the spatial nav binds ride on.
    assert_equal(Int(evdev_to_glfw(103)), KEY_UP)  # up arrow
    assert_equal(Int(evdev_to_glfw(108)), KEY_DOWN)  # down arrow (was unmapped)
    assert_equal(Int(evdev_to_glfw(105)), KEY_LEFT)  # left arrow
    assert_equal(Int(evdev_to_glfw(106)), KEY_RIGHT)  # right arrow
    assert_equal(Int(evdev_to_glfw(104)), KEY_PAGE_UP)  # (was GLFW DOWN!)
    assert_equal(Int(evdev_to_glfw(109)), KEY_PAGE_DOWN)
    assert_equal(Int(evdev_to_glfw(102)), KEY_HOME)
    assert_equal(Int(evdev_to_glfw(107)), KEY_END)
    assert_equal(Int(evdev_to_glfw(110)), KEY_INSERT)
    assert_equal(Int(evdev_to_glfw(111)), KEY_DELETE)

    # Representative keys on the other rows (letters are explicitly
    # mapped — their GLFW codes do not run sequentially in evdev order).
    assert_equal(Int(evdev_to_glfw(28)), KEY_ENTER)
    assert_equal(Int(evdev_to_glfw(1)), KEY_ESCAPE)
    assert_equal(Int(evdev_to_glfw(16)), KEY_Q)
    assert_equal(Int(evdev_to_glfw(30)), KEY_A)
    assert_equal(Int(evdev_to_glfw(44)), KEY_Z)
    assert_equal(Int(evdev_to_glfw(11)), KEY_ZERO)
    assert_equal(Int(evdev_to_glfw(57)), KEY_SPACE)

    # Unmapped codes pass through unchanged so unknown keys still arrive.
    assert_equal(Int(evdev_to_glfw(999)), 999)

    print("All keymap tests passed.")
