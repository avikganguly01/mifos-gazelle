import java.net.ServerSocket;

public class Sleeper {
    public static void main(String[] args) throws Exception {
        for (String a : args) {
            System.out.println(a);
        }
        System.out.flush();
        if (args.length > 1 && args[0].equals("--listen")) {
            new ServerSocket(Integer.parseInt(args[1]));
        }
        Thread.sleep(Long.MAX_VALUE);
    }
}
