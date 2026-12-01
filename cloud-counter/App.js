import { useState } from "react";
import { Pressable, StyleSheet, Text, View } from "react-native";

export default function App() {
  const [count, setCount] = useState(0);

  return (
    <View style={styles.screen}>
      <Text style={styles.heading}>First draft</Text>
      <Pressable
        accessibilityRole="button"
        onPress={() => setCount((current) => current + 1)}
        style={styles.button}
      >
        <Text style={styles.buttonText}>Count {count}</Text>
      </Pressable>
    </View>
  );
}

const styles = StyleSheet.create({
  screen: {
    flex: 1,
    justifyContent: "center",
    padding: 32,
    backgroundColor: "#f4f1eb",
  },
  heading: {
    color: "#162a32",
    fontSize: 40,
    fontWeight: "700",
    marginBottom: 20,
  },
  button: {
    alignItems: "center",
    backgroundColor: "#165d50",
    borderRadius: 12,
    padding: 18,
  },
  buttonText: { color: "white", fontSize: 19, fontWeight: "600" },
});
