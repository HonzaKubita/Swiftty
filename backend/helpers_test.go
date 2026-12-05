package main

import "os/exec"

type execCmd struct {
	path string
	args []string
	env  map[string]string
}

func (c *execCmd) run() int {
	cmd := exec.Command(c.path, c.args...)
	cmd.Env = envList(c.env)
	if err := cmd.Run(); err != nil {
		if exit, ok := err.(*exec.ExitError); ok {
			return exit.ExitCode()
		}
		return -1
	}
	return 0
}
