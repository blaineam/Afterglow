#!/usr/bin/perl
# UDP carried over a command's pipes, each datagram with its length in front. Used by stream_vm.mjs
# to join a phone in the Simulator to a streamer in a VM that has no network (see that file).
#   udp_over_pipe.pl connect HOST:PORT              pipes <-> a UDP server
#   udp_over_pipe.pl listen HOST:PORT COMMAND...    a UDP port <-> the pipes of COMMAND (the other end)
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
use IPC::Open2;

my ($mode, $address, @command) = @ARGV;
my ($in, $out, $child, $socket, $peer);
if ($mode eq 'connect') {
    $socket = IO::Socket::INET->new(PeerAddr => $address, Proto => 'udp') or die "connect $address: $!\n";
    ($in, $out) = (\*STDIN, \*STDOUT);
} else {
    $socket = IO::Socket::INET->new(LocalAddr => $address, Proto => 'udp') or die "listen $address: $!\n";
    $child = open2($in, $out, @command);
}
binmode $in;
binmode $out;
$SIG{PIPE} = sub { exit 0 };
$SIG{TERM} = $SIG{INT} = sub { kill 'TERM', $child if $child; exit 0 };

my $select = IO::Select->new($socket, $in);
my $waiting = '';
while (1) {
    for my $ready ($select->can_read) {
        if (fileno($ready) == fileno($socket)) {
            my $datagram;
            # A refusal (nothing listening yet) is an error here, and passes.
            my $from = $socket->recv($datagram, 65535);
            next unless defined $from;
            $peer = $from if $mode eq 'listen';
            my $message = pack('n', length $datagram) . $datagram;
            while (length $message) {
                my $n = syswrite($out, $message);
                defined $n or exit 0;
                substr($message, 0, $n) = '';
            }
        } else {
            sysread($in, $waiting, 65536, length $waiting) or exit 0;
            while (length $waiting >= 2) {
                my $size = unpack('n', $waiting);
                last if length($waiting) < 2 + $size;
                my $datagram = substr($waiting, 2, $size);
                substr($waiting, 0, 2 + $size) = '';
                if ($mode eq 'connect') { $socket->send($datagram) }
                elsif (defined $peer) { $socket->send($datagram, 0, $peer) }
            }
        }
    }
}
