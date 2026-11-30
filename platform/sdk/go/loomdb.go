// Package loomdb is a minimal Go host adapter for the loombox CLI.
package loomdb

import (
	"errors"
	"os"
	"os/exec"
	"strings"
)

type Client struct {
	Root   string
	Task   string
	Agent  string
	CLI    string
	Python string
}

func New(task, agent, root string) (*Client, error) {
	cli := os.Getenv("LOOMBOX_CLI")
	if cli == "" {
		cli = "platform/cli/loombox.py"
	}
	python := os.Getenv("PYTHON")
	if python == "" {
		python = "python3"
	}
	client := &Client{Root: root, Task: task, Agent: agent, CLI: cli, Python: python}
	if _, err := client.run("create", task, "--agent", agent); err != nil {
		return nil, err
	}
	return client, nil
}

func (c *Client) run(args ...string) (string, error) {
	full := append([]string{c.CLI, "--root", c.Root}, args...)
	command := exec.Command(c.Python, full...)
	output, err := command.CombinedOutput()
	text := strings.TrimSpace(string(output))
	if err != nil {
		if text == "" {
			text = err.Error()
		}
		return "", errors.New(text)
	}
	return text, nil
}

func (c *Client) Fact(subject, predicate, object string) (string, error) {
	return c.run("fact", c.Task, subject, predicate, object, "--agent", c.Agent)
}

func (c *Client) Observe(tool, status, summary string) (string, error) {
	return c.run("observe", c.Task, tool, status, summary, "--agent", c.Agent)
}

func (c *Client) Context(view string) (string, error) {
	args := []string{"context", c.Task, "--agent", c.Agent}
	if view != "" {
		args = append(args, "--view", view)
	}
	return c.run(args...)
}

func (c *Client) Why(field string) (string, error) {
	return c.run("why", c.Task, field, "--agent", c.Agent)
}

func (c *Client) Check() (string, error) {
	return c.run("check", c.Task, "--agent", c.Agent)
}