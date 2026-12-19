"""Service entry point reserved for the Slack publisher integration in G1b."""

import click


def main() -> None:
    """Keep the package command surface stable until the service is wired in."""
    raise click.ClickException("serve is not available until the policy service integration")
